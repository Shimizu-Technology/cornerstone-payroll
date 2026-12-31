# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Api::V1::Admin::Form941xCorrections", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let!(:organization) { create(:organization, status: "active") }
  let!(:company) { create(:company, organization: organization, name: "Harbor Supply Co") }
  let!(:org_admin) { create(:user, role: :org_admin, organization: organization, company: company) }
  let!(:accountant) { create(:user, role: :accountant, organization: organization, company: company) }
  let!(:client_user) { create(:user, :with_client_assignment, role: :client, organization: organization, company: company) }
  let(:base) { "/api/v1/admin/form_941x_corrections" }
  let(:fixture_path) { Rails.root.join("spec/fixtures/files/client_portal_upload.txt") }
  let(:create_payload) do
    {
      tax_year: 2026,
      quarter: 3,
      process_type: "underreported",
      part4_explanation: "Bonus wages were omitted from the original return.",
      amended_schedule_b: { depositor_schedule: "monthly" },
      cawr_w2_certification: {
        line_3_certified: true,
        w2_status: "w2_not_yet_filed",
        w2c_required: false,
        explanation: "Current-year 2026 Forms W-2 have not been filed yet."
      },
      line_values: {
        line_8_ss_wages: { corrected: "11000.00", previously_reported: "10000.00", share_split: "both_shares" },
        line_12_medicare_wages_tips: { corrected: "11000.00", previously_reported: "10000.00" }
      }
    }
  end

  around { |example| travel_to(Time.utc(2026, 12, 10, 2, 0, 0)) { example.run } } # 2026-12-10 12:00 ChST

  before do
    FileUtils.rm_rf(R2StorageService::LOCAL_STORAGE_ROOT)
    create(:company_assignment, user: accountant, company: company)
    ModuleSwitch.turn_on!(company, Form941xCorrection::SWITCH_KEY, actor: org_admin, expected_id: nil)
    act_as(org_admin)
  end

  def act_as(user, company_id: company.id)
    @acting_user = user
    @acting_company_id = company_id
    allow_any_instance_of(Api::V1::Admin::Form941xCorrectionsController).to receive(:current_user) { User.find(@acting_user.id) }
    allow_any_instance_of(Api::V1::Admin::Form941xCorrectionsController).to receive(:current_company_id) { @acting_company_id }
  end

  def json
    JSON.parse(response.body)
  end

  def create_correction
    post base, params: create_payload, as: :json
    expect(response).to have_http_status(:created), response.body
    json.fetch("data")
  end

  def upload(path, params = {})
    post path, params: { file: Rack::Test::UploadedFile.new(fixture_path, "text/plain") }.merge(params)
  end

  def logged_request
    output = StringIO.new
    original = ActionController::Base.logger
    ActionController::Base.logger = ActiveSupport::Logger.new(output).tap { |logger| logger.level = :debug }
    reported = []
    callback = ->(*, payload) { reported << payload[:params] }
    ActiveSupport::Notifications.subscribed(callback, "start_processing.action_controller") { yield }
    [ output.string, reported.sole ]
  ensure
    ActionController::Base.logger = original
  end

  def turn_switch_off!
    activation = CompanyModuleSwitch.open.find_by!(company_id: company.id, key: Form941xCorrection::SWITCH_KEY)
    ModuleSwitch.turn_off!(company, Form941xCorrection::SWITCH_KEY, actor: org_admin, expected_id: activation.id, reason: "Pause")
  end

  it "creates, lists, and shows corrections with computed Column 3/4 and Line 27 totals" do
    data = create_correction
    expect(data).to include("status" => "draft", "irs_disposition" => "pending", "total_tax_correction" => "153.00",
      "holds_quarter" => true)
    expect(data.dig("line_values", "line_8_ss_wages")).to include("difference" => "1000.00", "tax_correction" => "124.00")
    expect(data.dig("line_values", "totals", "line_27_total_tax_correction")).to eq("153.00")
    expect(data["warnings"]).to include(Form941x::Calculator::GUAM_W1_GUIDANCE)
    expect(data["readiness_blockers"].join).to include("Verify Column 2")

    get base
    expect(response).to have_http_status(:ok)
    expect(json["data"].map { |row| row["id"] }).to eq([ data["id"] ])
    expect(json["meta"]).to include("switch_on" => true, "can_write" => true, "can_mark_ready" => true)

    get "#{base}/#{data['id']}"
    expect(json.dig("data", "permissions")).to include("can_edit" => true, "can_void" => true, "can_record_disposition" => false)
  end

  it "previews without saving and returns 409 for a second pending correction in the quarter" do
    post "#{base}/preview", params: create_payload, as: :json
    expect(response).to have_http_status(:ok)
    expect(json.dig("data", "total_tax_correction")).to eq("153.00")
    expect(Form941xCorrection.count).to eq(0)

    create_correction
    post base, params: create_payload.merge(process_type: "overreported_claim", line_values: {
      line_8_ss_wages: { corrected: "9000", previously_reported: "10000" }
    }), as: :json
    expect(response).to have_http_status(:conflict)
    expect(json["code"]).to eq("quarter_hold")
  end

  it "refuses an invalid Claim with a clear Part 1 Line 2 error" do
    post base, params: create_payload.merge(process_type: "overreported_claim", overreporting_recovery_kind: "paid_refund_or_credit",
      line_values: { line_13_additional_medicare_wages: { corrected: "0", previously_reported: "50000" } }), as: :json
    expect(response).to have_http_status(:unprocessable_entity)
    expect(json["error"]).to include("Part 1 Line 2", "Additional Medicare Tax")
  end

  it "keeps recorded corrections readable after switch-off and refuses writes" do
    data = create_correction
    turn_switch_off!

    get base
    expect(response).to have_http_status(:ok)
    expect(json["meta"]).to include("switch_on" => false, "can_write" => false)
    get "#{base}/#{data['id']}"
    expect(response).to have_http_status(:ok)
    expect(json.dig("data", "permissions")).to include("can_edit" => false, "can_void" => false)

    patch "#{base}/#{data['id']}", params: { lock_version: data["lock_version"], part4_explanation: "Edit" }, as: :json
    expect(response).to have_http_status(:forbidden)
    expect(json["code"]).to eq("module_switch_off")
    post base, params: create_payload.merge(quarter: 2), as: :json
    expect(response).to have_http_status(:forbidden)
  end

  it "refuses clients, practice copies, and ready-to-file without client administration access" do
    act_as(client_user)
    get base
    expect(response).to have_http_status(:forbidden)

    practice = create(:company, organization: organization, payroll_environment: "migration_rehearsal",
      migration_source_company: company, migration_rehearsal_status: "ready", test_workspace_purpose: "sandbox",
      test_workspace_expires_at: 7.days.from_now)
    act_as(org_admin, company_id: practice.id)
    get base
    expect(response).to have_http_status(:forbidden)
    post base, params: create_payload, as: :json
    expect(response).to have_http_status(:forbidden)

    act_as(accountant)
    data = create_correction
    post "#{base}/#{data['id']}/mark_ready", params: { lock_version: data["lock_version"] }, as: :json
    expect(response).to have_http_status(:forbidden), response.body
  end

  it "returns 409 for a stale lock_version" do
    data = create_correction
    patch "#{base}/#{data['id']}", params: { lock_version: data["lock_version"] + 5, part4_explanation: "Edit" }, as: :json
    expect(response).to have_http_status(:conflict)
    expect(json["code"]).to eq("stale_object")
  end

  it "walks evidence, baseline, review, ready; refuses void after filing and releases on a verified disposition" do
    data = create_correction
    upload("#{base}/#{data['id']}/external_original_evidence", lock_version: data["lock_version"],
      external_original_reference: { original_filed_on: "2026-10-30", original_form_variant: "941", confirmation_number: "IRS-77" })
    expect(response).to have_http_status(:created), response.body
    original_doc_id = json.dig("data", "evidence", "external_original", "id")

    upload("#{base}/#{data['id']}/external_original_evidence", lock_version: json.dig("data", "lock_version"),
      external_original_reference: { original_filed_on: "2026-10-31", original_form_variant: "941" })
    expect(response).to have_http_status(:created)
    detail = json.fetch("data")
    replacement_id = detail.dig("evidence", "external_original", "id")
    expect(replacement_id).not_to eq(original_doc_id)
    expect(detail.dig("evidence", "history").map { |entry| entry["new_document_id"] }).to eq([ original_doc_id, replacement_id ])
    expect(AuditLog.where(action: "form_941x_corrections#evidence_linked", record_id: data["id"]).count).to eq(2)

    get "#{base}/#{data['id']}/documents/#{original_doc_id}/download"
    expect(response).to have_http_status(:ok)
    expect(response.headers["Cache-Control"]).to include("no-store")
    replaced = ClientDocument.find(original_doc_id)
    expect(replaced.evidence_retained).to be(true)
    expect { replaced.archive_or_destroy!(actor: org_admin) }.to raise_error(ClientDocument::RetainedEvidenceError)

    post "#{base}/#{data['id']}/verify_baseline", params: { lock_version: detail["lock_version"],
      expected_baseline_fingerprint: detail.dig("baseline", "fingerprint") }, as: :json
    expect(response).to have_http_status(:ok), response.body
    post "#{base}/#{data['id']}/review", params: { lock_version: json.dig("data", "lock_version") }, as: :json
    expect(response).to have_http_status(:ok), response.body
    post "#{base}/#{data['id']}/mark_ready", params: { lock_version: json.dig("data", "lock_version") }, as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(json.dig("data", "status")).to eq("ready_to_file")
    changes = AuditLog.where("action like 'form_941x_corrections%'").flat_map { |log| activity_changes(log.action, id: log.id) }
    expect(changes).to include("Status: Reviewed → Ready to file")

    Form941xCorrection.find(data["id"]).update_columns(status: "filed")
    turn_switch_off!
    get "#{base}/#{data['id']}"
    lock_version = json.dig("data", "lock_version")
    expect(json.dig("data", "permissions")).to include("can_void" => false, "can_record_disposition" => true)

    post "#{base}/#{data['id']}/void", params: { lock_version: lock_version, reason: "Mistake" }, as: :json
    expect(response).to have_http_status(:forbidden)

    post "#{base}/#{data['id']}/record_disposition",
      params: { lock_version: lock_version, irs_disposition: "applied_as_filed" }, as: :json
    expect(response).to have_http_status(:unprocessable_entity)
    expect(json["error"]).to include("IRS notice, transcript, or letter reference")

    post "#{base}/#{data['id']}/record_disposition",
      params: { lock_version: lock_version, irs_disposition: "applied_as_filed", reference: "IRS transcript 2027-01",
                disposition_date: "2026-12-09" }, as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(json.dig("data", "irs_disposition_metadata")).to eq("reference" => "IRS transcript 2027-01", "notice_date" => "2026-12-09")
    expect(json.dig("data", "verified_applied_deltas")).to eq("line_8_ss_wages" => "1000.00", "line_12_medicare_wages_tips" => "1000.00")
    expect(json.dig("data", "holds_quarter")).to be(false)

    get "#{base}/#{data['id']}/documents/#{original_doc_id}/download"
    expect(response).to have_http_status(:ok)
  end

  it "flags the workspace in company navigation while the switch is on, and after switch-off once records exist" do
    allow_any_instance_of(Api::V1::CompaniesController).to receive(:current_user) { User.find(@acting_user.id) }
    other = create(:company, organization: organization, name: "Reef Freight Co")
    flags = lambda do
      get "/api/v1/companies"
      response.parsed_body.fetch("companies").to_h { |row| [ row["id"], row["form_941x_workspace_available"] ] }
    end

    expect(flags.call).to include(company.id => true, other.id => nil)
    turn_switch_off!
    expect(flags.call[company.id]).to be_nil

    latest = CompanyModuleSwitch.where(company_id: company.id, key: Form941xCorrection::SWITCH_KEY).order(:id).last
    ModuleSwitch.turn_on!(company, Form941xCorrection::SWITCH_KEY, actor: org_admin, expected_id: latest.id)
    create_correction
    turn_switch_off!
    expect(flags.call[company.id]).to be(true)
  end

  it "requires verification proof to record a denial" do
    data = create_correction
    Form941xCorrection.find(data["id"]).update_columns(status: "filed")

    post "#{base}/#{data['id']}/record_disposition",
      params: { lock_version: data["lock_version"], irs_disposition: "denied", reference: "Letter 105C" }, as: :json
    expect(response).to have_http_status(:unprocessable_entity)
    expect(json["error"]).to include("explain how you verified")
    expect(Form941xCorrection.find(data["id"]).irs_disposition).to eq("pending")
  end

  it "requires the loaded lock_version for proof uploads and returns 409 when it is stale" do
    data = create_correction
    path = "#{base}/#{data['id']}/statute_extension_evidence"

    upload(path, statute_extension_authority: "Form 872 signed 2026-11-01")
    expect(response).to have_http_status(:unprocessable_entity)
    expect(json["error"]).to include("lock_version is required")

    upload(path, lock_version: data["lock_version"] + 1, statute_extension_authority: "Form 872 signed 2026-11-01")
    expect(response).to have_http_status(:conflict)
    expect(json["code"]).to eq("stale_object")
    expect(Form941xCorrection.find(data["id"]).statute_extension_document_id).to be_nil

    upload(path, lock_version: data["lock_version"], statute_extension_authority: "Form 872 signed 2026-11-01")
    expect(response).to have_http_status(:created), response.body
  end

  it "lists accepted in-app Form 941 originals and links one as the correction's source" do
    original = PayrollFilingRecord.create!(company: company, filing_type: "federal_941", tax_year: 2026, quarter: 3,
      status: "accepted", submitted_at: Time.current, confirmation_number: "MEF-Q3", source_fingerprint: "a" * 64)
    PayrollFilingRecord.create!(company: company, filing_type: "federal_941", tax_year: 2026, quarter: 2,
      status: "rejected", submitted_at: Time.current, confirmation_number: "MEF-REJ", source_fingerprint: "b" * 64)

    get base
    expect(json.dig("meta", "original_filing_records")).to eq([
      { "id" => original.id, "tax_year" => 2026, "quarter" => 3, "status" => "accepted", "confirmation_number" => "MEF-Q3",
        "submitted_at" => original.submitted_at.iso8601 }
    ])

    post base, params: create_payload.merge(original_filing_record_id: original.id), as: :json
    expect(response).to have_http_status(:created), response.body
    expect(json.dig("data", "original_filing_record_id")).to eq(original.id)
    expect(json.dig("data", "readiness_blockers").join).not_to include("Link the accepted Form 941 original")
  end

  describe "IRS Form 941-X Part 1 process rules" do
    it "refuses a Claim whose Line 27 is $0.00 and files the prior-year Line 13 wage-only change as an Adjustment" do
      wage_only = {
        tax_year: 2025, quarter: 4, part4_explanation: "Additional Medicare wages were overstated.",
        overreporting_recovery_kind: "paid_refund_or_credit",
        line_values: { line_13_additional_medicare_wages: { corrected: "20000", previously_reported: "21000",
          additional_medicare_wage_only: true } }
      }
      post base, params: wage_only.merge(process_type: "overreported_claim"), as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(json["error"]).to include("needs a negative Line 27")

      post base, params: wage_only.merge(process_type: "overreported_adjustment"), as: :json
      expect(response).to have_http_status(:created), response.body
      expect(json.dig("data", "total_tax_correction")).to eq("0.00")
    end

    it "keeps unpaid abatement on the Claim process" do
      abatement = {
        tax_year: 2026, quarter: 3, part4_explanation: "Social security wages were overstated.",
        overreporting_recovery_kind: "unpaid_abatement", unpaid_assessment_reference: "CP504 2026-11",
        line_values: { line_8_ss_wages: { corrected: "9000", previously_reported: "10000" } }
      }
      post base, params: abatement.merge(process_type: "overreported_adjustment"), as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(json["error"]).to include("Choose Overreported (Claim)")

      post base, params: abatement.merge(process_type: "overreported_claim"), as: :json
      expect(response).to have_http_status(:created), response.body
      expect(json.dig("data", "amendment_track")).to eq("claim")
    end
  end

  describe "request log filtering" do
    it "keeps worksheet line amounts out of preview, create, and update logs" do
      [ [ :post, "#{base}/preview" ], [ :post, base ] ].each do |verb, path|
        log, params = logged_request { public_send(verb, path, params: create_payload, as: :json) }
        expect(response).to have_http_status(:ok).or have_http_status(:created)
        expect(params.fetch("line_values")).to eq("[FILTERED]")
        expect(params.fetch("part4_explanation")).to eq("[FILTERED]")
        expect(log).not_to include("11000.00", "10000.00", "Bonus wages")
      end

      id = Form941xCorrection.last.id
      log, params = logged_request do
        patch "#{base}/#{id}", params: { lock_version: Form941xCorrection.last.lock_version, prior_claim_reference: "Claim 843-77",
          line_values: { line_8_ss_wages: { corrected: "12345.67", previously_reported: "10000.00" } } }, as: :json
      end
      expect(response).to have_http_status(:ok), response.body
      expect(params.fetch("line_values")).to eq("[FILTERED]")
      expect(log).not_to include("12345.67", "Claim 843-77")
    end

    it "keeps IRS-applied deltas out of record_disposition logs, including bracketed form params" do
      data = create_correction
      Form941xCorrection.find(data["id"]).update_columns(status: "filed")

      log, params = logged_request do
        post "#{base}/#{data['id']}/record_disposition", params: {
          lock_version: data["lock_version"], irs_disposition: "partially_allowed", reference: "CP 2027-01",
          note: "Transcript reviewed", verified_applied_deltas: { line_8_ss_wages: "765.43" }
        }
      end
      expect(response).to have_http_status(:ok), response.body
      expect(params.fetch("verified_applied_deltas")).to eq("[FILTERED]")
      expect(log).not_to include("765.43")

      filter = ActiveSupport::ParameterFilter.new(Rails.application.config.filter_parameters)
      filtered = filter.filter("verified_applied_deltas[line_8_ss_wages]" => "765.43",
        "line_values%5Bline_8_ss_wages%5D%5Bcorrected%5D" => "11000", "irs_disposition_metadata" => { "reference" => "x" },
        "unpaid_assessment_reference" => "CP504", "irs_impermissible_notice_reference" => "Letter", "irs_disposition" => "denied")
      expect(filtered.except("irs_disposition").values).to all(eq("[FILTERED]"))
      expect(filtered["irs_disposition"]).to eq("denied")
    end

    it "masks a record_disposition reference sent in the query string, including the request-start line" do
      data = create_correction
      Form941xCorrection.find(data["id"]).update_columns(status: "filed")
      output = StringIO.new
      # Production logs at info, which leaves out SQL bind values (the audit
      # trail stores the reference by design).
      capture = ActiveSupport::Logger.new(output).tap { |logger| logger.level = :info }
      Rails.logger.broadcast_to(capture)
      begin
        post "#{base}/#{data['id']}/record_disposition?reference=DEMO-123&%72eference=DEMO-456&disposition_date=2026-12-03" \
             "&irs_disposition=denied", params: { lock_version: data["lock_version"], note: "Letter on file" }, as: :json
      ensure
        Rails.logger.stop_broadcasting_to(capture)
      end

      expect(response).to have_http_status(:ok), response.body
      started = output.string.lines.find { |line| line.include?("Started POST") }
      expect(started).to be_present, output.string
      expect(started).to include("record_disposition?", "reference=[FILTERED]", "irs_disposition=[FILTERED]")
      expect(output.string).not_to include("DEMO-123", "DEMO-456", "2026-12-03")
      # Rack keeps the last of the repeated keys; the URL-encoded one decodes to `reference`.
      expect(json.dig("data", "irs_disposition_metadata")).to include("reference" => "DEMO-456", "notice_date" => "2026-12-03")

      output = StringIO.new
      capture = ActiveSupport::Logger.new(output).tap { |logger| logger.level = :debug }
      Rails.logger.broadcast_to(capture)
      begin
        get "#{base}?reference=keep"
      ensure
        Rails.logger.stop_broadcasting_to(capture)
      end
      expect(output.string.lines.find { |line| line.include?("Started GET") }).to include("reference=keep")
    end

    it "masks every record_disposition query value, whatever the encoded key, and leaves other endpoints readable" do
      data = create_correction
      Form941xCorrection.find(data["id"]).update_columns(status: "filed")
      output = StringIO.new
      capture = ActiveSupport::Logger.new(output).tap { |logger| logger.level = :info }
      Rails.logger.broadcast_to(capture)
      begin
        post "#{base}/#{data['id']}/record_disposition?%69rs_disposition_metadata%5Breference%5D=DEMO-REF&%6Eote=DEMO-NOTE",
          params: { lock_version: data["lock_version"], irs_disposition: "denied" }, as: :json
        get "#{base}?reference=keep"
      ensure
        Rails.logger.stop_broadcasting_to(capture)
      end

      expect(output.string.lines.find { |line| line.include?("Started POST") }).to include("record_disposition?", "[FILTERED]")
      expect(output.string).not_to include("DEMO-REF", "DEMO-NOTE")
      expect(output.string.lines.find { |line| line.include?("Started GET") }).to include("reference=keep")
    end

    it "keeps IRS notice IDs, confirmation numbers, and statute-extension authority out of request logs" do
      data = create_correction
      log, params = logged_request do
        upload("#{base}/#{data['id']}/external_original_evidence", lock_version: data["lock_version"],
          external_original_reference: { original_filed_on: "2026-10-30", original_form_variant: "941", confirmation_number: "CONF-55123" })
      end
      expect(response).to have_http_status(:created), response.body
      expect(params.fetch("external_original_reference")).to eq("[FILTERED]")
      expect(log).not_to include("CONF-55123")

      log, params = logged_request do
        upload("#{base}/#{data['id']}/statute_extension_evidence", lock_version: json.dig("data", "lock_version"),
          statute_extension_authority: "Form 872 consent AUTH-99812")
      end
      expect(response).to have_http_status(:created), response.body
      expect(params.fetch("statute_extension_authority")).to eq("[FILTERED]")
      expect(log).not_to include("AUTH-99812")

      Form941xCorrection.find(data["id"]).update_columns(status: "filed")
      lock_version = Form941xCorrection.find(data["id"]).lock_version
      log, params = logged_request do
        post "#{base}/#{data['id']}/record_disposition", params: { lock_version: lock_version, irs_disposition: "denied",
          irs_disposition_metadata: { reference: "CP-NOTICE-7781", note: "Transcript TRN-4410 reviewed", notice_date: "2026-12-01" } },
          as: :json
      end
      expect(response).to have_http_status(:ok), response.body
      expect(params.fetch("irs_disposition_metadata")).to eq("[FILTERED]")
      expect(log).not_to include("CP-NOTICE-7781", "TRN-4410")
      expect(json.dig("data", "irs_disposition_metadata")).to eq("reference" => "CP-NOTICE-7781",
        "note" => "Transcript TRN-4410 reviewed", "notice_date" => "2026-12-01")

      second = create_correction
      Form941xCorrection.find(second["id"]).update_columns(status: "filed")
      log, params = logged_request do
        post "#{base}/#{second['id']}/record_disposition", params: { lock_version: second["lock_version"], irs_disposition: "denied",
          reference: "LTR-105C-3321", disposition_date: "2026-12-02", note: "Letter on file" }
      end
      expect(response).to have_http_status(:ok), response.body
      expect(params.values_at("reference", "disposition_date", "note")).to all(eq("[FILTERED]"))
      expect(log).not_to include("LTR-105C-3321")
      expect(json.dig("data", "irs_disposition_metadata")).to include("reference" => "LTR-105C-3321", "notice_date" => "2026-12-02")

      filter = ActiveSupport::ParameterFilter.new(Rails.application.config.filter_parameters)
      expect(filter.filter("confirmation_number" => "CONF-1", "statute_extension_authority" => "AUTH",
        "irs_disposition_reference" => "CP", "disposition_reference" => "CP").values).to all(eq("[FILTERED]"))
      expect(filter.filter("reference" => "keep")).to eq("reference" => "keep")
    end
  end

  describe "review regressions" do
    def filed_correction(with_mef_rejection: false)
      data = create_correction
      record = Form941xCorrection.find(data["id"])
      if with_mef_rejection
        orig = PayrollFilingRecord.create!(
          company: company, filing_type: "federal_941", tax_year: record.tax_year, quarter: record.quarter,
          status: "accepted", submitted_at: Time.utc(2026, 10, 30, 2, 0, 0), confirmation_number: "MEF-ORIG",
          source_fingerprint: "a" * 64
        )
        ev_doc = create(:client_document, company: company, uploaded_by: org_admin, category: "filing_evidence",
          visible_to_client: false, scan_status: "clean")
        attempt = PayrollFilingRecord.create!(
          company: company, filing_type: "federal_941", tax_year: record.tax_year, quarter: record.quarter,
          agency: "", filing_kind: "amendment", sequence_number: 1, amendment_track: record.amendment_track,
          lineage_preserved: true, supersedes_filing_record: orig, effective_baseline_filing_record: orig,
          status: "rejected", submitted_at: Time.utc(2026, 12, 10, 1, 0, 0), resolved_at: Time.utc(2026, 12, 10, 1, 5, 0),
          confirmation_number: "MEF-ATT-1", source_fingerprint: "b" * 64
        )
        PayrollFilingEvent.create!(
          payroll_filing_record: attempt, company: company, recorded_by: org_admin, evidence_document: ev_doc,
          event_type: "submitted", from_status: nil, to_status: "submitted", occurred_at: Time.utc(2026, 12, 10, 1, 0, 0),
          reference_number: "MEF-ATT-1", preparer_name: "Staff", source_fingerprint: "b" * 64,
          correction_record_type: "Form941xCorrection", correction_record_id: record.id, idempotency_key: SecureRandom.uuid
        )
        PayrollFilingEvent.create!(
          payroll_filing_record: attempt, company: company, recorded_by: org_admin, evidence_document: ev_doc,
          event_type: "rejected", from_status: "submitted", to_status: "rejected", occurred_at: Time.utc(2026, 12, 10, 1, 5, 0),
          reference_number: "MEF-REJ-1", preparer_name: "Staff", source_fingerprint: "b" * 64,
          source_snapshot: {
            "mef_rejection" => {
              "mef_processing_rejection" => true, "mef_submission_id" => "MEF-SUB-1",
              "rejected_at" => "2026-12-10T01:05:00Z", "reject_codes" => [ "F941X-001" ],
              "filing_record_id" => attempt.id
            }
          },
          idempotency_key: SecureRandom.uuid
        )
        record.update_columns(status: "filed", amendment_filing_record_id: attempt.id)
      else
        record.update_columns(status: "filed")
      end
      data
    end

    it "rejects non-string outcome proof and a non-affirmative unfiled confirmation" do
      data = filed_correction(with_mef_rejection: true)
      path = "#{base}/#{data['id']}/record_disposition"
      [
        { irs_disposition: "denied", reference: {}, note: "Checked" },
        { irs_disposition: "denied", irs_disposition_metadata: { reference: "Letter 105C", note: {} } },
        { irs_disposition: "denied", irs_disposition_metadata: "Letter 105C" },
        { irs_disposition: "abandoned_unfiled", irs_disposition_metadata: { reference: "MeF", note: "Rejected" }, unfiled_confirmation: "false " },
        { irs_disposition: "abandoned_unfiled", irs_disposition_metadata: { reference: "MeF", note: "Rejected" }, unfiled_confirmation: "no" }
      ].each do |payload|
        post path, params: payload.merge(lock_version: data["lock_version"]), as: :json
        expect(response).to have_http_status(:unprocessable_entity), payload.inspect
      end
      expect(Form941xCorrection.find(data["id"]).irs_disposition).to eq("pending")

      post path, params: { lock_version: data["lock_version"], irs_disposition: "abandoned_unfiled", unfiled_confirmation: true,
        irs_disposition_metadata: { reference: "MeF rejection", note: "MeF rejected it" } }, as: :json
      expect(response).to have_http_status(:ok), response.body
    end

    it "returns 409 when Column 2 is verified against a stale baseline fingerprint and exposes it on preview and detail" do
      data = create_correction
      upload("#{base}/#{data['id']}/external_original_evidence", lock_version: data["lock_version"],
        external_original_reference: { original_filed_on: "2026-10-30", original_form_variant: "941" })
      detail = json.fetch("data")
      expect(detail.dig("baseline", "fingerprint")).to match(/\A\h{64}\z/)

      post "#{base}/#{data['id']}/verify_baseline", params: { lock_version: detail["lock_version"],
        expected_baseline_fingerprint: "0" * 64 }, as: :json
      expect(response).to have_http_status(:conflict)
      expect(json["code"]).to eq("stale_baseline")

      post "#{base}/#{data['id']}/verify_baseline", params: { lock_version: detail["lock_version"] }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)

      post "#{base}/preview", params: create_payload.merge(correction_id: data["id"]), as: :json
      expect(response).to have_http_status(:ok)
      expect(json["data"]).to include("baseline_verified" => false,
        "process_bars" => { "overreported_adjustment" => [], "overreported_claim" => [] })
      expect(json.dig("data", "baseline_fingerprint")).to match(/\A\h{64}\z/)
    end

    it "saves a stale verified mixed split against the live Column 2, then verifies it again" do
      service = Form941x::CorrectionService.new(actor: org_admin)
      document = lambda do
        create(:client_document, company: company, uploaded_by: org_admin, category: "filing_evidence", visible_to_client: false,
          scan_status: "clean")
      end
      attach = lambda do |correction|
        service.attach_evidence!(correction: correction, field: "external_original", lock_version: correction.lock_version,
          client_document_id: document.call.id, external_original_reference: { original_filed_on: "2026-10-30", original_form_variant: "941" })
      end
      verify = lambda do |correction|
        service.verify_baseline!(correction: correction, lock_version: correction.lock_version,
          expected_baseline_fingerprint: Form941x::CorrectionService.baseline_fingerprint(correction))
      end
      mixed = ->(employer) { { corrected: "900", previously_reported: "1000", share_split: "mixed", employee_share_wage_delta: "-40",
                               employer_share_wage_delta: employer } }

      seed = service.create!(company: company, attributes: create_payload.merge(line_values: {
        line_8_ss_wages: { corrected: "1100", previously_reported: "1000" } }))
      seed = verify.call(attach.call(seed))
      group = SecureRandom.uuid
      seed.update_columns(status: "filed", correction_group_id: group)
      claim = Form941xCorrection.create!(company: company, tax_year: 2026, quarter: 3, sequence_number: 2,
        process_type: "overreported_claim", amendment_track: "claim", correction_group_id: group,
        overreporting_recovery_kind: "paid_refund_or_credit", part4_explanation: "Wages were overreported")
      claim = service.update!(correction: claim, attributes: { lock_version: claim.lock_version,
        line_values: { "line_8_ss_wages" => mixed.call("-100").stringify_keys } })
      claim = verify.call(attach.call(claim))
      service.record_disposition!(correction: seed.reload, lock_version: seed.lock_version, disposition: "applied_as_filed",
        reference: "IRS transcript", note: "Checked the account transcript.")

      patch "#{base}/#{claim.id}", params: { lock_version: claim.lock_version,
        line_values: { line_8_ss_wages: mixed.call("-200") } }, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(json.dig("data", "baseline", "verified")).to be(false)
      expect(json.dig("data", "line_values", "line_8_ss_wages", "previously_reported")).to eq("1100.00")

      post "#{base}/#{claim.id}/verify_baseline", params: { lock_version: json.dig("data", "lock_version"),
        expected_baseline_fingerprint: json.dig("data", "baseline", "fingerprint") }, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(json.dig("data", "baseline", "verified")).to be(true)
    end

    it "previews process bars for a barred Adjustment and an actually-withheld Claim" do
      post "#{base}/preview", params: create_payload.merge(prior_claim_for_same_overpayment: true, line_values: {
        line_13_additional_medicare_wages: { corrected: "10000", previously_reported: "20000" }
      }), as: :json
      expect(response).to have_http_status(:ok)
      bars = json.dig("data", "process_bars")
      expect(bars["overreported_adjustment"].join).to include("Claim was already filed")
      expect(bars["overreported_claim"].join).to include("Part 1 Line 2", "Additional Medicare Tax")
    end

    it "refuses one-share splits on underreported increases and Lines 6-7 for a Form 941-SS original" do
      post base, params: create_payload.merge(line_values: {
        line_8_ss_wages: { corrected: "11000", previously_reported: "10000", share_split: "employer_only" }
      }), as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(json["error"]).to include("apply only to overreported decreases")

      post base, params: create_payload.merge(tax_year: 2023, quarter: 4), as: :json
      expect(response).to have_http_status(:created), response.body
      data = json.fetch("data")
      upload("#{base}/#{data['id']}/external_original_evidence", lock_version: data["lock_version"],
        external_original_reference: { original_filed_on: "2024-01-30", original_form_variant: "941_ss" })
      expect(response).to have_http_status(:created), response.body
      expect(json.dig("data", "effective_original_form_variant")).to eq("941_ss")
      patch "#{base}/#{data['id']}", params: { lock_version: json.dig("data", "lock_version"), includes_us_fit_withholding: true,
        line_values: { line_7_fit_withheld: { corrected: "100", previously_reported: "0" },
                       line_8_ss_wages: { corrected: "11000", previously_reported: "10000" } } }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(json["error"]).to include("Form 941-SS")
    end

    it "refuses a Form 941-SS original for Q3 2026, since Form 941-SS was discontinued after 2023" do
      data = create_correction
      upload("#{base}/#{data['id']}/external_original_evidence", lock_version: data["lock_version"],
        external_original_reference: { original_filed_on: "2026-10-30", original_form_variant: "941_ss" })
      expect(response).to have_http_status(:unprocessable_entity)
      expect(json["error"]).to include("Form 941-SS was discontinued after 2023", "use Form 941")
      expect(Form941xCorrection.find(data["id"]).external_original_reference).to be_nil
    end

    it "refuses an employee-only mixed reduction: the employer share covers the entire decrease" do
      payload = create_payload.merge(process_type: "overreported_adjustment", overreporting_recovery_kind: "paid_refund_or_credit",
        line_values: { line_8_ss_wages: { corrected: "900", previously_reported: "1000", share_split: "mixed",
                                          employee_share_wage_delta: "-100", employer_share_wage_delta: "0" } })
      post base, params: payload, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(json["error"]).to include("employer-share amount must equal the full Column 3 difference (-100.00)",
        "IRS Form 941-X instructions")

      payload[:line_values][:line_8_ss_wages].merge!(employee_share_wage_delta: "-40", employer_share_wage_delta: "-100")
      post base, params: payload, as: :json
      expect(response).to have_http_status(:created), response.body
      expect(json.dig("data", "line_values", "line_8_ss_wages", "tax_correction")).to eq("-8.68")
    end

    it "refuses a blank Column 1 on a line with Column 2 instead of saving it as $0.00" do
      post base, params: create_payload.merge(process_type: "overreported_adjustment", line_values: {
        line_8_ss_wages: { corrected: "", previously_reported: "124.00" }
      }), as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(json["error"]).to include("Line 8: enter Column 1 (Corrected)")
      expect(Form941xCorrection.count).to eq(0)
    end

    it "accepts a 1-cent rounding Adjustment and a $0.00 overreported Adjustment with no recovery kind" do
      post base, params: create_payload.merge(line_values: {
        line_8_ss_wages: { corrected: "1000.01", previously_reported: "1000.00" },
        line_6_fit_wages: { corrected: "0", previously_reported: "0" }
      }), as: :json
      expect(response).to have_http_status(:created), response.body
      expect(json.dig("data", "total_tax_correction")).to eq("0.00")
      expect(json.dig("data", "line_values").keys).to contain_exactly("line_8_ss_wages", "totals")

      post base, params: { tax_year: 2025, quarter: 4, process_type: "overreported_adjustment", part4_explanation: "Overstated.",
        line_values: { line_13_additional_medicare_wages: { corrected: "20000", previously_reported: "21000",
          additional_medicare_wage_only: true } } }, as: :json
      expect(response).to have_http_status(:created), response.body
      expect(json.dig("data", "overreporting_recovery_kind")).to be_nil
      expect(json.dig("data", "readiness_blockers").join).not_to include("recovers paid tax")
    end

    it "checks raw JSON numbers before Float rounding hides extra precision" do
      raw_post = lambda do |path, body, method: :post|
        public_send(method, path, params: body, headers: { "CONTENT_TYPE" => "application/json", "ACCEPT" => "application/json" })
      end

      raw_post.call(base, '{"tax_year":2026,"quarter":3,"process_type":"underreported","part4_explanation":"Bonus.",' \
        '"line_values":{"line_8_ss_wages":{"corrected":999999999999.99001,"previously_reported":10000}}}')
      expect(response).to have_http_status(:unprocessable_entity)
      expect(json["error"]).to include("Line 8: Column 1 must be a dollar amount")
      raw_post.call("#{base}/preview", '{"tax_year":2026,"quarter":3,"process_type":"underreported",' \
        '"line_values":{"line_8_ss_wages":{"corrected":1000000000000,"previously_reported":10000}}}')
      expect(response).to have_http_status(:unprocessable_entity)

      raw_post.call(base, '{"tax_year":2026,"quarter":3,"process_type":"overreported_adjustment",' \
        '"overreporting_recovery_kind":"paid_refund_or_credit","part4_explanation":"Overstated.",' \
        '"line_values":{"line_8_ss_wages":{"corrected":"900","previously_reported":"1000","share_split":"mixed",' \
        '"employee_share_wage_delta":-40.001,"employer_share_wage_delta":-100}}}')
      expect(response).to have_http_status(:unprocessable_entity)
      expect(json["error"]).to include("Line 8: employee share must be a dollar amount")
      expect(Form941xCorrection.count).to eq(0)

      data = create_correction
      Form941xCorrection.find(data["id"]).update_columns(status: "filed")
      raw_post.call("#{base}/#{data['id']}/record_disposition", %({"lock_version":#{data['lock_version']},) +
        '"irs_disposition":"partially_allowed","reference":"CP 2027-01","note":"Transcript reviewed",' \
        '"verified_applied_deltas":{"line_8_ss_wages":500.005}}')
      expect(response).to have_http_status(:unprocessable_entity)
      expect(json["error"]).to include("Verified delta for Line 8 must be a dollar amount")
      expect(Form941xCorrection.find(data["id"]).irs_disposition).to eq("pending")

      raw_post.call("#{base}/#{data['id']}/record_disposition", %({"lock_version":#{data['lock_version']},) +
        '"irs_disposition":"partially_allowed","reference":"CP 2027-01","note":"Transcript reviewed",' \
        '"verified_applied_deltas":{"line_8_ss_wages":500.5}}')
      expect(response).to have_http_status(:ok), response.body
      expect(json.dig("data", "verified_applied_deltas")).to eq("line_8_ss_wages" => "500.50")

      follow_up = create_correction
      raw_post.call("#{base}/#{follow_up['id']}", %({"lock_version":#{follow_up['lock_version']},) +
        '"line_values":{"line_8_ss_wages":{"corrected":"12000","previously_reported":"10500.501"}}}', method: :patch)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(json["error"]).to include("Line 8: Column 2 must be a dollar amount")
      raw_post.call("#{base}/#{follow_up['id']}", %({"lock_version":#{follow_up['lock_version']},) +
        '"line_values":{"line_8_ss_wages":{"corrected":"12000","previously_reported":10500.501}}}', method: :patch)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(json["error"]).to include("Line 8: Column 2 must be a dollar amount")
    end

    it "rejects over-precise numeric amounts and flags unsupported tax years for CPA review" do
      post base, params: create_payload.merge(line_values: {
        line_8_ss_wages: { corrected: 1100.006, previously_reported: 1000 }
      }), as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(json["error"]).to include("Line 8: Column 1 must be a dollar amount")

      post base, params: create_payload.merge(tax_year: 2012), as: :json
      expect(response).to have_http_status(:created), response.body
      expect(json.dig("data", "manual_cpa_review_required")).to be(true)
      expect(json.dig("data", "manual_cpa_review_reasons").join).to include("Tax year 2012")
    end
  end

  it "suggests Column 1 only from live payroll" do
    allow_any_instance_of(Form941GuAggregator).to receive(:generate).and_return(
      lines: { line5a_ss_wages: 1500, line5b_ss_tips: 0, line5c_medicare_wages: 1500, line5d_add_medicare_wages: 0 }
    )
    get "#{base}/suggest_corrected", params: { tax_year: 2026, quarter: 3 }
    expect(response).to have_http_status(:ok)
    expect(json["data"]).to include("column" => "corrected")
    expect(json.dig("data", "corrected", "line_8_ss_wages")).to eq("1500.00")
  end

  it "serializes linked same-company agency notices on index and show, including after switch-off" do
    correction = create_correction
    notice = AgencyNotices::NoticeService.new(actor: org_admin).create!(
      company: company,
      attributes: {
        agency: "irs",
        notice_code: "CP161",
        title: "Form 941 Q3 balance inquiry",
        tax_year: 2026,
        quarter: 3,
        notice_date: "2026-12-01",
        received_on: "2026-12-03",
        response_due_on: "2026-12-20",
        linked_form_941x_id: correction["id"]
      }
    )

    get base
    expect(response).to have_http_status(:ok), response.body
    index_row = json.fetch("data").find { |row| row["id"] == correction["id"] }
    expect(index_row["linked_agency_notices"]).to contain_exactly(
      include(
        "id" => notice.id,
        "agency" => "irs",
        "notice_code" => "CP161",
        "title" => "Form 941 Q3 balance inquiry",
        "status" => "open",
        "response_due_on" => "2026-12-20"
      )
    )

    activation = CompanyModuleSwitch.open.find_by!(company: company, key: Form941xCorrection::SWITCH_KEY)
    ModuleSwitch.turn_off!(company, Form941xCorrection::SWITCH_KEY, actor: org_admin, expected_id: activation.id, reason: "Testing switch-off readability")

    get "#{base}/#{correction['id']}"
    expect(response).to have_http_status(:ok), response.body
    expect(json.dig("meta", "switch_on")).to be(false)
    expect(json.dig("data", "linked_agency_notices")).to contain_exactly(
      include("id" => notice.id, "notice_code" => "CP161")
    )
  end

  it "redacts SSN-shaped text in linked agency notice titles and notice codes on index and show while preserving ordinary codes" do
    correction = create_correction
    ssn_notice = AgencyNotices::NoticeService.new(actor: org_admin).create!(
      company: company,
      attributes: {
        agency: "irs",
        notice_code: "CP161-123-45-6789",
        title: "Form 941 Q3 inquiry for 987654321",
        tax_year: 2026,
        quarter: 3,
        notice_date: "2026-12-01",
        received_on: "2026-12-03",
        response_due_on: "2026-12-20",
        linked_form_941x_id: correction["id"]
      }
    )
    ordinary_notice = AgencyNotices::NoticeService.new(actor: org_admin).create!(
      company: company,
      attributes: {
        agency: "ssa",
        notice_code: "CAWR-2025",
        title: "Form 941 reconciliation follow-up",
        tax_year: 2025,
        notice_date: "2026-12-01",
        received_on: "2026-12-03",
        response_due_on: "2026-12-25",
        linked_form_941x_id: correction["id"]
      }
    )

    expected_notices = [
      include(
        "id" => ssn_notice.id,
        "notice_code" => "CP161-[REDACTED]",
        "title" => "Form 941 Q3 inquiry for [REDACTED]"
      ),
      include(
        "id" => ordinary_notice.id,
        "notice_code" => "CAWR-2025",
        "title" => "Form 941 reconciliation follow-up"
      )
    ]

    get base
    expect(response).to have_http_status(:ok), response.body
    index_row = json.fetch("data").find { |row| row["id"] == correction["id"] }
    expect(index_row["linked_agency_notices"]).to match_array(expected_notices)
    expect(response.body).not_to include("123-45-6789", "987654321")

    get "#{base}/#{correction['id']}"
    expect(response).to have_http_status(:ok), response.body
    expect(json.dig("data", "linked_agency_notices")).to match_array(expected_notices)
    expect(response.body).not_to include("123-45-6789", "987654321")
  end

  describe "statute evaluation" do
    let(:claim_payload) do
      {
        tax_year: 2022, quarter: 4, process_type: "overreported_claim", overreporting_recovery_kind: "paid_refund_or_credit",
        part4_explanation: "Social security wages were overstated.", overpayment_paid_on: "2025-01-24",
        lookback_eligible_payment_total: "124.00",
        line_values: { line_8_ss_wages: { corrected: "9000.00", previously_reported: "10000.00", share_split: "both_shares" } }
      }
    end

    it "returns the structured statute evaluation on preview, and bars the Adjustment inside 90 days when filing date is known" do
      late_original = PayrollFilingRecord.create!(company: company, filing_type: "federal_941", tax_year: 2022, quarter: 4,
        status: "accepted", submitted_at: Time.utc(2024, 1, 24, 2, 0, 0), confirmation_number: "MEF-2022Q4-PREV",
        source_fingerprint: "d" * 64)

      post "#{base}/preview", params: claim_payload.merge(process_type: "overreported_adjustment",
        original_filing_record_id: late_original.id), as: :json
      expect(response).to have_http_status(:ok), response.body
      data = json.fetch("data")
      evaluation = data.fetch("statute_evaluation")

      expect(evaluation).to include("effective_filing_date" => "2026-12-10", "filing_date_basis" => "current_chst_date",
        "deemed_filing_date" => "2023-04-15", "two_year_payment_expires_on" => "2027-01-25",
        "refund_statute_expires_on" => "2027-01-25", "remaining_refund_days" => 46, "adjustment_blocked_90_day" => true,
        "refund_statute_expired" => false, "original_filed_on" => "2024-01-24", "three_year_expires_on" => "2027-01-25",
        "governing_cap_basis" => "section_6511b2_three_year_lookback", "lookback_start_date" => "2023-12-10",
        "recoverable_cap" => "124.00", "requested_refund" => "124.00", "cap_exceeded" => false,
        "section_7502_proof_required" => false, "manual_cpa_review_required" => false)
      expect(evaluation["adjustment_blocking_reasons"].join).to include("Only 46 days remain")
      expect(data.dig("process_bars", "overreported_adjustment").join).to include("Only 46 days remain")
      expect(data["errors"].join).to include("Only 46 days remain")
      expect(data.dig("process_bars", "overreported_claim")).to eq([])
    end

    it "persists statute inputs and exposes stored dates and the live evaluation on detail" do
      post base, params: claim_payload, as: :json
      expect(response).to have_http_status(:created), response.body
      created = json.fetch("data")

      patch "#{base}/#{created['id']}", params: {
        lock_version: created["lock_version"], expected_filing_date: "2026-12-20",
        qualifying_postmark_proof: { relies_on_section_7502: true, proof_type: "certified_registered_mail", postmark_date: "2026-12-09",
                                     carrier_or_channel: "USPS Certified Mail", tracking_or_receipt_reference: "TRACK-0001" },
        has_statute_consent_agreement: false, statute_extension_recoverable_cap: "50.00"
      }, as: :json
      expect(response).to have_http_status(:ok), response.body
      data = json.fetch("data")

      expect(data).to include("overpayment_paid_on" => "2025-01-24", "lookback_eligible_payment_total" => "124.00",
        "expected_filing_date" => "2026-12-20", "statute_extension_recoverable_cap" => "50.00",
        "has_statute_consent_agreement" => false)
      expect(data["qualifying_postmark_proof"]).to include("relies_on_section_7502" => true, "postmark_date" => "2026-12-09")
      expect(data["stored_statute_dates"]).to include("two_year_payment_expires_on" => "2027-01-25",
        "refund_statute_expires_on" => "2027-01-25")
      expect(data["statute_evaluation"]).to include("effective_filing_date" => "2026-12-09", "filing_date_basis" => "section_7502_postmark",
        "section_7502_proof_required" => true, "section_7502_proof_valid" => true, "remaining_refund_days" => 47)
    end

    it "refuses imprecise payment totals and malformed 7502 proof" do
      post base, params: claim_payload.merge(lookback_eligible_payment_total: 124.005), as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(json["error"]).to include("Lookback-eligible payment total must be a dollar amount")

      post base, params: claim_payload.merge(qualifying_postmark_proof: "mailed"), as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(json["error"]).to include("Section 7502 proof must be an object")
    end

    it "keeps 7502 proof, payment references, and lookback totals out of request logs" do
      log, params = logged_request do
        post base, params: claim_payload.merge(
          qualifying_postmark_proof: { proof_type: "usps_postmark", tracking_or_receipt_reference: "TRACK-77123" },
          underpayment_payment_reference: "EFTPS-55190", statute_extension_recoverable_cap: "88.12"
        ), as: :json
      end
      expect(response).to have_http_status(:created), response.body
      expect(params.values_at("qualifying_postmark_proof", "underpayment_payment_reference", "lookback_eligible_payment_total",
        "statute_extension_recoverable_cap")).to all(eq("[FILTERED]"))
      expect(log).not_to include("TRACK-77123", "EFTPS-55190", "88.12")
    end

    it "refuses creating an overreported Adjustment inside 90 days once the filing date is known" do
      late_original = PayrollFilingRecord.create!(company: company, filing_type: "federal_941", tax_year: 2022, quarter: 4,
        status: "accepted", submitted_at: Time.utc(2024, 1, 24, 2, 0, 0), confirmation_number: "MEF-2022Q4-BAR",
        source_fingerprint: "e" * 64)

      post base, params: claim_payload.merge(process_type: "overreported_adjustment",
        original_filing_record_id: late_original.id), as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(json["error"]).to include("Only 46 days remain", "file an overreported Claim instead")
      expect(Form941xCorrection.count).to eq(0)
    end

    it "allows creating a 2022 Adjustment draft claiming consent before attaching proof, then enforces consent at review" do
      original_2022 = PayrollFilingRecord.create!(company: company, filing_type: "federal_941", tax_year: 2022, quarter: 4,
        status: "accepted", submitted_at: Time.utc(2023, 1, 31, 2, 0, 0), confirmation_number: "MEF-2022Q4-REQ",
        source_fingerprint: "f" * 64)
      consent_payload = claim_payload.merge(
        process_type: "overreported_adjustment",
        original_filing_record_id: original_2022.id,
        overpayment_paid_on: "2023-01-31",
        has_statute_consent_agreement: true,
        consent_executed_on: "2025-12-01",
        consent_assessment_expires_on: "2028-04-15",
        consent_refund_expires_on: "2028-10-15",
        statute_extension_authority: "Signed Form SS-10 consent",
        statute_extension_recoverable_cap: "124.00",
        amended_schedule_b: { depositor_schedule: "monthly" },
        part2_certifications: { line_4a_repaid_or_reimbursed: true },
        cawr_w2_certification: {
          line_3_certified: true,
          w2_status: "w2_already_accurate",
          w2c_required: false,
          explanation: "Filed 2022 Forms W-2 accurately reported employee wages."
        }
      )

      post base, params: consent_payload, as: :json
      expect(response).to have_http_status(:created), response.body
      draft = json.fetch("data")
      expect(draft["status"]).to eq("draft")

      post "#{base}/#{draft['id']}/verify_baseline", params: {
        lock_version: draft["lock_version"], expected_baseline_fingerprint: draft.dig("baseline", "fingerprint")
      }, as: :json
      expect(response).to have_http_status(:ok), response.body
      verified = json.fetch("data")

      post "#{base}/#{verified['id']}/review", params: { lock_version: verified["lock_version"] }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(json["error"]).to include("signed consent agreement file")

      consent_doc = create(:client_document, company: company, uploaded_by: org_admin, category: "filing_evidence", scan_status: "clean")
      post "#{base}/#{verified['id']}/statute_extension_evidence", params: {
        lock_version: verified["lock_version"], client_document_id: consent_doc.id
      }, as: :json
      expect(response).to have_http_status(:created), response.body
      attached = json.fetch("data")

      post "#{base}/#{attached['id']}/review", params: { lock_version: attached["lock_version"] }, as: :json
      expect(response).to have_http_status(:ok), response.body
      reviewed = json.fetch("data")

      post "#{base}/#{reviewed['id']}/mark_ready", params: { lock_version: reviewed["lock_version"] }, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(json.dig("data", "status")).to eq("ready_to_file")
    end

    it "allows creating an external-original 2022 Adjustment draft without original_filed_on and blocks review until verified" do
      post base, params: claim_payload.merge(process_type: "overreported_adjustment", overpayment_paid_on: "2025-06-01"), as: :json
      expect(response).to have_http_status(:created), response.body
      draft = json.fetch("data")
      expect(draft["status"]).to eq("draft")

      post "#{base}/#{draft['id']}/review", params: { lock_version: draft["lock_version"] }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(json["error"]).to include("Record when the original Form 941 was filed")
    end

    it "retains and audits a linked statute extension document and refuses cross-company or archived documents" do
      post base, params: claim_payload, as: :json
      expect(response).to have_http_status(:created), response.body
      created = json.fetch("data")
      path = "#{base}/#{created['id']}/statute_extension_evidence"

      other_company = create(:company, organization: organization, name: "Island Marine Co")
      foreign = create(:client_document, company: other_company, uploaded_by: org_admin, category: "filing_evidence", scan_status: "clean")
      post path, params: { lock_version: created["lock_version"], client_document_id: foreign.id }, as: :json
      expect(response).to have_http_status(:not_found)

      archived = create(:client_document, company: company, uploaded_by: org_admin, category: "filing_evidence", scan_status: "clean",
        archived_at: Time.current)
      post path, params: { lock_version: created["lock_version"], client_document_id: archived.id }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(json["error"]).to include("Archived files")

      valid_doc = create(:client_document, company: company, uploaded_by: org_admin, category: "filing_evidence", scan_status: "clean")
      post path, params: {
        lock_version: created["lock_version"], client_document_id: valid_doc.id,
        statute_extension_authority: "Signed Form SS-10 consent"
      }, as: :json
      expect(response).to have_http_status(:created), response.body
      data = json.fetch("data")
      expect(data["has_statute_consent_agreement"]).to be(true)
      expect(data.dig("evidence", "statute_extension", "id")).to eq(valid_doc.id)
      expect(valid_doc.reload.evidence_retained).to be(true)
      log = AuditLog.find_by!(action: Form941xCorrection::EVIDENCE_AUDIT_ACTION, record_id: created["id"])
      expect(log.metadata).to include("field" => "statute_extension", "new_document_id" => valid_doc.id)
    end

    it "surfaces 4-part interest-free checks and routes exclusions to manual CPA review" do
      post base, params: create_payload.merge(
        discovery_date: "2026-11-20", expected_filing_date: "2026-12-15",
        underpayment_paid_on: "2026-12-10", underpayment_payment_reference: "EFTPS-0001",
        interest_free_exclusion_reason: "irs_notice_and_demand"
      ), as: :json
      expect(response).to have_http_status(:created), response.body
      data = json.fetch("data")
      evaluation = data.fetch("statute_evaluation")

      expect(evaluation["discovery_due_date"]).to eq("2027-02-01")
      expect(evaluation["timely_by_discovery_due_date"]).to be(true)
      expect(evaluation["interest_free_eligible"]).to be(false)
      expect(evaluation["interest_free_checks"].map { |c| [ c["key"], c["status"] ] }).to eq([
        [ "open_assessment_period", "pass" ],
        [ "timely_by_discovery_due_date", "pass" ],
        [ "full_payment_by_filing", "pass" ],
        [ "no_statutory_exclusion", "fail" ]
      ])
      expect(data["manual_cpa_review_required"]).to be(true)
      expect(data["manual_cpa_review_reasons"].join).to include("IRS notice and demand")
    end

    it "does not leak another company's original filing date on preview" do
      other_company = create(:company, organization: organization, name: "Lagoon Parts Co")
      foreign_original = PayrollFilingRecord.create!(company: other_company, filing_type: "federal_941", tax_year: 2022, quarter: 4,
        status: "accepted", submitted_at: Time.utc(2025, 2, 1, 2, 0, 0), confirmation_number: "MEF-OTHER", source_fingerprint: "c" * 64)

      post "#{base}/preview", params: claim_payload.merge(original_filing_record_id: foreign_original.id), as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(json.dig("data", "statute_evaluation", "original_filed_on")).to be_nil
    end
  end

  describe "Schedule B, W-2c linkage, worksheet PDF, and transactional filing binding (p1.08)" do
    it "downloads the Guam-adjusted worksheet PDF with security headers, audit logging, switch-off readability, and client/practice blocks" do
      data = create_correction
      get "#{base}/#{data['id']}/worksheet_pdf"
      expect(response).to have_http_status(:ok)
      expect(response.media_type).to eq("application/pdf")
      expect(response.headers["Cache-Control"]).to include("private", "no-store")
      expect(response.headers["X-Content-Type-Options"]).to eq("nosniff")
      expect(response.body).to start_with("%PDF")

      log = AuditLog.find_by!(action: "form_941x_corrections#worksheet_pdf", record_id: data["id"])
      expect(log.event_category).to eq("document_access")
      expect(log.metadata).to include("status" => "draft", "schedule_b_mode" => "not_applicable_monthly", "draft" => true)
      expect(log.metadata.to_s).not_to include("Bonus wages")

      # Stays readable after switch-off
      turn_switch_off!
      get "#{base}/#{data['id']}/worksheet_pdf"
      expect(response).to have_http_status(:ok)

      # Blocked for clients
      act_as(client_user)
      get "#{base}/#{data['id']}/worksheet_pdf"
      expect(response).to have_http_status(:forbidden)
    end

    it "rejects a forged cross-company linked_w2c_batch_id with a non-enumerating 422 and rejects imprecise Schedule B JSON amounts" do
      other_company = create(:company, organization: organization, name: "Coral Logistics Co")
      foreign_batch = W2cCorrectionBatch.create!(company: other_company, tax_year: 2026, sequence_number: 1,
        target_agencies: %w[ssa drt], reason_summary: "Other company")

      post base, params: create_payload.merge(linked_w2c_batch_id: foreign_batch.id), as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      foreign_error = json["error"]

      post base, params: create_payload.merge(linked_w2c_batch_id: 999_999_999), as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(json["error"]).to eq(foreign_error)

      # Imprecise >2-decimal JSON number inside amended_schedule_b is refused before Float rounding
      raw_body = create_payload.merge(
        amended_schedule_b: { depositor_schedule: "semiweekly", original_line_12_total_tax: 1000.005 }
      ).to_json
      post base, params: raw_body, headers: { "CONTENT_TYPE" => "application/json" }
      expect(response).to have_http_status(:unprocessable_entity)
      expect(json["error"]).to include("Amended Schedule B")
    end

    it "binds a ready Form 941-X through POST /api/v1/admin/payroll_filing_records/events and exposes filing_submission state" do
      allow_any_instance_of(Api::V1::Admin::PayrollFilingRecordsController).to receive(:current_user) { User.find(@acting_user.id) }
      allow_any_instance_of(Api::V1::Admin::PayrollFilingRecordsController).to receive(:current_company_id) { @acting_company_id }

      original = PayrollFilingRecord.create!(company: company, filing_type: "federal_941", tax_year: 2026, quarter: 3,
        status: "accepted", submitted_at: Time.utc(2026, 10, 30, 2, 0, 0), confirmation_number: "MEF-Q3", source_fingerprint: "a" * 64)
      post base, params: create_payload.merge(original_filing_record_id: original.id), as: :json
      expect(response).to have_http_status(:created), response.body
      data = json.fetch("data")

      post "#{base}/#{data['id']}/verify_baseline", params: {
        lock_version: data["lock_version"], expected_baseline_fingerprint: data.dig("baseline", "fingerprint")
      }, as: :json
      expect(response).to have_http_status(:ok), response.body
      post "#{base}/#{data['id']}/review", params: { lock_version: json.dig("data", "lock_version") }, as: :json
      expect(response).to have_http_status(:ok), response.body
      post "#{base}/#{data['id']}/mark_ready", params: { lock_version: json.dig("data", "lock_version") }, as: :json
      expect(response).to have_http_status(:ok), response.body
      ready = json.fetch("data")
      expect(ready.dig("filing_submission", "can_submit")).to be(true)

      post "/api/v1/admin/payroll_filing_records/events", params: {
        filing_type: "federal_941",
        tax_year: 2026,
        quarter: 3,
        filing_kind: "amendment",
        amendment_track: "adjustment",
        event_type: "submitted",
        expected_head_id: ready.dig("filing_submission", "chain_head_id"),
        expected_effective_baseline_id: ready.dig("filing_submission", "effective_baseline_id"),
        correction_record_type: "Form941xCorrection",
        correction_record_id: ready["id"],
        occurred_at: Time.current.iso8601,
        reference_number: "MEF-941X-001",
        preparer_name: "Staff Preparer",
        notes: "Submitted Q3 2026 Form 941-X",
        idempotency_key: SecureRandom.uuid,
        file: Rack::Test::UploadedFile.new(fixture_path, "text/plain")
      }
      expect(response).to have_http_status(:created), response.body

      get "#{base}/#{ready['id']}"
      expect(response).to have_http_status(:ok)
      filed = json.fetch("data")
      expect(filed["status"]).to eq("filed")
      expect(filed["amendment_filing_record_id"]).to be_present
      expect(filed["irs_disposition"]).to eq("pending")
      expect(filed.dig("filing_submission", "can_record_outcome")).to be(true)
      expect(filed.dig("filing_submission", "can_reopen_after_rejection")).to be(false)

      # Record rejection outcome -> can_reopen_after_rejection becomes true
      post "/api/v1/admin/payroll_filing_records/events", params: {
        filing_type: "federal_941",
        tax_year: 2026,
        quarter: 3,
        filing_kind: "amendment",
        amendment_track: "adjustment",
        event_type: "rejected",
        filing_record_id: filed["amendment_filing_record_id"],
        expected_head_id: filed["amendment_filing_record_id"],
        expected_effective_baseline_id: original.id,
        occurred_at: (Time.current + 1.minute).iso8601,
        reference_number: "MEF-REJ-001",
        preparer_name: "Staff Preparer",
        notes: "Rejected by MeF",
        idempotency_key: SecureRandom.uuid,
        file: Rack::Test::UploadedFile.new(fixture_path, "text/plain")
      }
      expect(response).to have_http_status(:created), response.body

      get "#{base}/#{ready['id']}"
      expect(response).to have_http_status(:ok)
      rejected = json.fetch("data")
      expect(rejected.dig("permissions", "can_reopen_after_rejection")).to be(true)
      expect(rejected.dig("filing_submission", "can_reopen_after_rejection")).to be(true)

      # Reopen requires switch-on and valid lock_version
      post "#{base}/#{rejected['id']}/reopen_after_rejection", params: { lock_version: rejected["lock_version"] }, as: :json
      expect(response).to have_http_status(:ok), response.body
      reopened = json.fetch("data")
      expect(reopened["status"]).to eq("draft")
      expect(reopened["amendment_filing_record_id"]).to eq(filed["amendment_filing_record_id"])
      expect(reopened["irs_disposition"]).to eq("pending")
      expect(reopened.dig("permissions", "can_edit")).to be(true)
      expect(reopened.dig("permissions", "can_void")).to be(false)
      expect(reopened.dig("filing_submission", "can_resubmit")).to be(false)
    end
  end

  describe "paired mixed-error Adjustment + Claim correction groups" do
    let!(:original_q3) do
      PayrollFilingRecord.create!(
        company: company,
        filing_type: "federal_941",
        tax_year: 2026,
        quarter: 3,
        status: "accepted",
        submitted_at: Time.utc(2026, 10, 30, 2, 0, 0),
        confirmation_number: "MEF-Q3-ORIG",
        source_fingerprint: "a" * 64
      )
    end

    let(:paired_payload) do
      {
        tax_year: 2026,
        quarter: 3,
        original_filing_record_id: original_q3.id,
        discovery_date: "2026-11-15",
        expected_filing_date: "2026-12-15",
        amended_schedule_b: { depositor_schedule: "monthly" },
        cawr_w2_certification: {
          line_3_certified: true,
          w2_status: "w2_not_yet_filed",
          w2c_required: false,
          explanation: "Current-year 2026 Forms W-2 have not been filed yet."
        },
        part4_explanation: "Omitted bonus SS wages and overstated Medicare wages.",
        line_values: {
          line_8_ss_wages: { corrected: "101000.00", previously_reported: "100000.00" },
          line_12_medicare_wages_tips: { corrected: "50000.00", previously_reported: "100000.00" }
        },
        claim_attributes: {
          overreporting_recovery_kind: "paid_refund_or_credit",
          overpayment_paid_on: "2026-10-30",
          lookback_eligible_payment_total: "20000.00",
          part2_certifications: { line_5a_repaid_or_reimbursed: true }
        }
      }
    end

    it "creates a paired group, enforces Claim credit prohibition on Adjustment, and exposes paired_sibling in detail" do
      post "#{base}/create_paired_group", params: paired_payload, as: :json
      expect(response).to have_http_status(:created), response.body

      data = json.fetch("data")
      group_id = data.fetch("correction_group_id")
      adjustment = data.fetch("adjustment")
      claim = data.fetch("claim")

      expect(group_id).to match(/\A[0-9a-f-]{36}\z/)
      expect(adjustment).to include(
        "process_type" => "underreported",
        "amendment_track" => "adjustment",
        "correction_group_id" => group_id,
        "paired_941x_correction_id" => claim["id"],
        "paired_claim_credit_prohibited" => true,
        "paired_claim_credit_notice" => Form941x::StatuteEngine::PAIRED_CLAIM_CREDIT_PROHIBITED_NOTICE
      )
      expect(adjustment.dig("statute_evaluation", "interest_free_eligible")).to be(false)
      expect(adjustment.dig("paired_sibling", "id")).to eq(claim["id"])
      expect(claim).to include(
        "process_type" => "overreported_claim",
        "amendment_track" => "claim",
        "correction_group_id" => group_id,
        "paired_941x_correction_id" => adjustment["id"]
      )
      expect(claim.dig("paired_sibling", "id")).to eq(adjustment["id"])

      # Claim-credit payment reference on paired Adjustment is refused with 422
      patch "#{base}/#{adjustment['id']}", params: {
        lock_version: adjustment["lock_version"],
        underpayment_paid_on: "2026-12-10",
        underpayment_payment_reference: "Paired Claim credit"
      }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(json["error"]).to include("prohibit applying a paired Form 941-X Claim credit")

      # Unrelated 3rd correction in Q3 2026 is blocked with 409 quarter_hold
      post base, params: create_payload.merge(original_filing_record_id: original_q3.id), as: :json
      expect(response).to have_http_status(:conflict)
      expect(json["code"]).to eq("quarter_hold")
    end

    it "splits an existing unfiled draft into a paired group via split_into_paired_group" do
      draft = create_correction
      post "#{base}/#{draft['id']}/split_into_paired_group", params: {
        lock_version: draft["lock_version"],
        claim_attributes: {
          overreporting_recovery_kind: "paid_refund_or_credit",
          line_values: {
            line_12_medicare_wages_tips: { corrected: "9000.00", previously_reported: "10000.00" }
          }
        }
      }, as: :json
      expect(response).to have_http_status(:ok), response.body

      data = json.fetch("data")
      expect(data.dig("adjustment", "id")).to eq(draft["id"])
      expect(data.dig("adjustment", "paired_941x_correction_id")).to eq(data.dig("claim", "id"))
      expect(data.dig("claim", "paired_941x_correction_id")).to eq(draft["id"])
    end

    it "enforces attempt-bound MeF rejection verification over HTTP when attempt #1 lacks confirmed MeF rejection and attempt #2 was MeF-rejected" do
      allow_any_instance_of(Api::V1::Admin::PayrollFilingRecordsController).to receive(:current_user) { User.find(@acting_user.id) }
      allow_any_instance_of(Api::V1::Admin::PayrollFilingRecordsController).to receive(:current_company_id) { @acting_company_id }

      post "#{base}/create_paired_group", params: paired_payload, as: :json
      expect(response).to have_http_status(:created), response.body
      adj = json.dig("data", "adjustment")
      group_id = json.dig("data", "correction_group_id")

      post "#{base}/#{adj['id']}/verify_baseline", params: {
        lock_version: adj["lock_version"],
        expected_baseline_fingerprint: adj.dig("baseline", "fingerprint")
      }, as: :json
      expect(response).to have_http_status(:ok), response.body
      post "#{base}/#{adj['id']}/review", params: { lock_version: json.dig("data", "lock_version") }, as: :json
      expect(response).to have_http_status(:ok), response.body
      post "#{base}/#{adj['id']}/mark_ready", params: { lock_version: json.dig("data", "lock_version") }, as: :json
      expect(response).to have_http_status(:ok), response.body

      # Submit attempt #1
      post "/api/v1/admin/payroll_filing_records/events", params: {
        filing_type: "federal_941", tax_year: 2026, quarter: 3, filing_kind: "amendment", amendment_track: "adjustment",
        event_type: "submitted", expected_head_id: original_q3.id, expected_effective_baseline_id: original_q3.id,
        correction_group_id: group_id, correction_record_type: "Form941xCorrection", correction_record_id: adj["id"],
        occurred_at: Time.utc(2026, 12, 10, 1, 0, 0).iso8601, reference_number: "MEF-ATT-1", preparer_name: "Staff",
        notes: "Attempt 1", idempotency_key: SecureRandom.uuid,
        file: Rack::Test::UploadedFile.new(fixture_path, "text/plain")
      }
      expect(response).to have_http_status(:created), response.body
      attempt_1_id = json.dig("recorded_filing", "id")

      # Reject attempt #1 WITHOUT confirmed MeF processing rejection proof
      post "/api/v1/admin/payroll_filing_records/events", params: {
        filing_type: "federal_941", tax_year: 2026, quarter: 3, filing_kind: "amendment", amendment_track: "adjustment",
        event_type: "rejected", filing_record_id: attempt_1_id, expected_head_id: attempt_1_id,
        expected_effective_baseline_id: original_q3.id, occurred_at: Time.utc(2026, 12, 10, 1, 5, 0).iso8601,
        reference_number: "REJ-1", preparer_name: "Staff", notes: "Unconfirmed rejection",
        idempotency_key: SecureRandom.uuid, file: Rack::Test::UploadedFile.new(fixture_path, "text/plain")
      }
      expect(response).to have_http_status(:created), response.body

      # Resubmit attempt #2 and record confirmed MeF processing rejection
      post "/api/v1/admin/payroll_filing_records/events", params: {
        filing_type: "federal_941", tax_year: 2026, quarter: 3, filing_kind: "amendment", amendment_track: "adjustment",
        event_type: "resubmitted", filing_record_id: attempt_1_id, expected_head_id: attempt_1_id,
        expected_effective_baseline_id: original_q3.id, correction_group_id: group_id,
        correction_record_type: "Form941xCorrection", correction_record_id: adj["id"],
        occurred_at: Time.utc(2026, 12, 10, 1, 10, 0).iso8601, reference_number: "MEF-ATT-2", preparer_name: "Staff",
        notes: "Attempt 2", idempotency_key: SecureRandom.uuid,
        file: Rack::Test::UploadedFile.new(fixture_path, "text/plain")
      }
      expect(response).to have_http_status(:created), response.body
      attempt_2_id = json.dig("recorded_filing", "id")

      post "/api/v1/admin/payroll_filing_records/events", params: {
        filing_type: "federal_941", tax_year: 2026, quarter: 3, filing_kind: "amendment", amendment_track: "adjustment",
        event_type: "rejected", filing_record_id: attempt_2_id, expected_head_id: attempt_2_id,
        expected_effective_baseline_id: original_q3.id, occurred_at: Time.utc(2026, 12, 10, 1, 15, 0).iso8601,
        reference_number: "REJ-2", preparer_name: "Staff", notes: "MeF duplicate reject",
        mef_processing_rejection: "true", mef_submission_id: "MEF-DUP-002",
        rejected_at: Time.utc(2026, 12, 10, 1, 15, 0).iso8601, reject_codes: [ "R0000-902", "EMP-123-45-6789" ],
        idempotency_key: SecureRandom.uuid, file: Rack::Test::UploadedFile.new(fixture_path, "text/plain")
      }
      expect(response).to have_http_status(:created), response.body

      get "#{base}/#{adj['id']}"
      expect(response).to have_http_status(:ok)
      detail_data = json.fetch("data")
      expect(detail_data["submission_attempts"].map { |a| a["id"] }).to eq([ attempt_1_id, attempt_2_id ])
      expect(detail_data["submission_attempts"].last.dig("mef_rejection", "reject_codes")).to eq([ "R0000-902", "EMP-[REDACTED]" ])
      expect(response.body).not_to include("123-45-6789")
      expect(detail_data["submission_attempts"].first["proof_document_id"]).to be_present
      expect(detail_data["submission_attempts"].first["proof_filename"]).to be_present
      proof_doc = ClientDocument.find(detail_data["submission_attempts"].first["proof_document_id"])
      proof_doc.update_column(:file_name, "proof-123-45-6789.pdf")
      allow_any_instance_of(R2StorageService).to receive(:download).and_return("%PDF-1.4\n941x-proof\n%%EOF")
      get "#{base}/#{adj['id']}/documents/#{proof_doc.id}/download"
      expect(response).to have_http_status(:ok), response.body
      expect(response.headers["Content-Disposition"]).not_to include("123-45-6789")
      expect(response.headers["Content-Disposition"]).to include("REDACTED")
      expect(response.body).to include("941x-proof")
      expect(detail_data.dig("abandoned_unfiled_eligibility", "eligible")).to be(false)
      expect(detail_data.dig("abandoned_unfiled_eligibility", "unconfirmed_attempt_ids")).to eq([ attempt_1_id ])

      # abandoned_unfiled MUST be refused (422)
      post "#{base}/#{adj['id']}/record_disposition", params: {
        lock_version: detail_data["lock_version"],
        irs_disposition: "abandoned_unfiled",
        unfiled_confirmation: true,
        irs_disposition_metadata: { reference: "MEF-DUP-002", note: "Attempt 2 rejected" }
      }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(json["error"]).to include("withdrawn_or_resolved")

      # withdrawn_or_resolved succeeds
      post "#{base}/#{adj['id']}/record_disposition", params: {
        lock_version: detail_data["lock_version"],
        irs_disposition: "withdrawn_or_resolved",
        irs_disposition_metadata: { reference: "IRS-TRANSCRIPT-W1", note: "Confirmed withdrawn with IRS" }
      }, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(json.dig("data", "irs_disposition")).to eq("withdrawn_or_resolved")
    end
  end
end
