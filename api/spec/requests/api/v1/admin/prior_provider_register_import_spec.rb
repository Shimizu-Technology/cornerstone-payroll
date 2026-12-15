# frozen_string_literal: true

require "rails_helper"

# p3.03 (#869): the Prior Provider History API under payroll.register_import.
RSpec.describe "Api::V1::Admin::PriorProviderHistories register import", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  before do
    ActiveJob::Base.queue_adapter = :test
    travel_to(Time.utc(2026, 12, 10, 2))
    @company, @admin, @employees, @runs, @payload = history_fixture(period_count: 1, year: 2027, ss_wage_base: 192_300)
    @payload["takeover_on"] = "2027-02-01"
    commit_native_run!(@company, @admin, @employees, start_date: Date.new(2026, 12, 1), end_date: Date.new(2026, 12, 14), pay_date: Date.new(2026, 12, 18))
    travel_to(Time.utc(2027, 2, 10, 2))
    @accountant = create(:user, company: @company, organization: @company.organization, role: "accountant")
    CompanyAssignment.create!(user: @accountant, company: @company, granted_by: @admin)
    @actor = @admin
    allow_any_instance_of(Api::V1::Admin::PriorProviderHistoriesController).to receive(:current_user) { @actor }
    allow_any_instance_of(Api::V1::Admin::PriorProviderHistoriesController).to receive(:current_company_id) { @company.id }
  end

  after do
    travel_back
    HistoricalImportSourceFile.where(company: @company).find_each { |file| R2StorageService.new.delete(file.storage_key) }
  end

  it "reports the switch, the selected tax year and the cross-year block, and refuses cross-year drafts while off" do
    get "/api/v1/admin/prior_provider_histories", params: { tax_year: 2027 }
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to include("register_import_enabled" => false, "tax_year" => 2027, "cross_year_blocked" => true, "can_administer" => true)

    put "/api/v1/admin/prior_provider_histories/draft", params: { payload: @payload, step: 1, tax_year: 2027 }, as: :json
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["error"]).to eq(PriorProviderHistory::TaxYearScope::CROSS_YEAR_OFF_ERROR)
    expect(PriorProviderHistoryDraft.where(company: @company)).to be_empty

    register_import_on!(@company, @admin)
    @actor = @accountant
    get "/api/v1/admin/prior_provider_histories", params: { tax_year: 2027 }
    expect(response.parsed_body).to include("register_import_enabled" => true, "cross_year_blocked" => false, "can_administer" => false)
    expect(response.parsed_body["candidates"].map { |candidate| candidate["run_id"] }).to eq([ @runs.first.id ])
    get "/api/v1/admin/prior_provider_histories", params: { tax_year: 2026 }
    expect(response.parsed_body["candidates"]).to be_empty
    put "/api/v1/admin/prior_provider_histories/draft", params: { payload: @payload, step: 1, tax_year: 2027 }, as: :json
    expect(response).to have_http_status(:ok), response.body

    # Discarding never needs the switch.
    register_import_off!(@company, @admin)
    delete "/api/v1/admin/prior_provider_histories/draft", params: { tax_year: 2027 }
    expect(response).to have_http_status(:no_content)
    expect(PriorProviderHistoryDraft.where(company: @company)).to be_empty
  end

  it "records under the switch, then requires client administration and the quarter confirmation to activate after switch-off" do
    register_import_on!(@company, @admin)
    @actor = @accountant
    post "/api/v1/admin/prior_provider_histories/preview", params: { payload: @payload }, as: :json
    expect(response.parsed_body["ready"]).to be(true), response.body
    post "/api/v1/admin/prior_provider_histories", params: { payload: JSON.generate(@payload), preview_digest: response.parsed_body.fetch("digest"),
      idempotency_key: "register-import-2027", files: [ history_upload ], acknowledgement: PriorProviderHistory::Conversion::ACKNOWLEDGEMENT }
    expect(response).to have_http_status(:created), response.body
    onboarding = response.parsed_body.fetch("onboarding")
    expect(onboarding).to include("requires_admin_activation" => true, "mid_quarter_takeover" => true, "takeover_quarter" => 1, "can_reverse" => true)
    register_import_off!(@company, @admin)

    activate = lambda do |params = {}|
      post "/api/v1/admin/prior_provider_histories/#{onboarding['id']}/activate",
        params: { acknowledgement: PriorProviderHistory::Activation::ACKNOWLEDGEMENT }.merge(params)
    end
    activate.call(quarter_confirmation: history_quarter_confirmation)
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body["error"]).to eq(PriorProviderHistory::Authorization::ADMIN_ERROR_MESSAGE)

    @actor = @admin
    activate.call
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["error"]).to include("falls mid-quarter")
    activate.call(quarter_confirmation: history_quarter_confirmation(deposit_custody: "client"))
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body["onboarding"]).to include("status" => "active", "can_reverse" => true)
    expect(response.parsed_body.dig("onboarding", "takeover_quarter_confirmation")).to include("filing_party" => "cornerstone", "deposit_custody" => "client")

    post "/api/v1/admin/prior_provider_histories/#{onboarding['id']}/reverse", params: { reason: "Corrected register", acknowledgement: PriorProviderHistory::Reversal::ACKNOWLEDGEMENT }
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("onboarding", "status")).to eq("reversed")
  end
end

# A January client finishing December's single-year history with the switch
# off: the page opens on the suggested runs' year, not the business year.
RSpec.describe "Api::V1::Admin::PriorProviderHistories in January with December runs", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  around { |example| travel_to(Time.utc(2027, 1, 12, 2)) { example.run } }

  before do
    @company, @admin, @employees, @runs, @payload = history_fixture(period_count: 1, year: 2026)
    @runs.first.update_columns(start_date: Date.new(2026, 12, 1), end_date: Date.new(2026, 12, 14), pay_date: Date.new(2026, 12, 18))
    allow_any_instance_of(Api::V1::Admin::PriorProviderHistoriesController).to receive(:current_user) { @admin }
    allow_any_instance_of(Api::V1::Admin::PriorProviderHistoriesController).to receive(:current_company_id) { @company.id }
  end

  it "selects the suggested runs' tax year, leaves the single-year form open, and saves its draft" do
    expect(ModuleSwitch.on?(@company, ModuleSwitch::REGISTER_IMPORT_KEY)).to be(false)
    get "/api/v1/admin/prior_provider_histories"
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to include("business_date" => "2027-01-12", "tax_year" => 2026, "cross_year_blocked" => false, "register_import_enabled" => false)
    expect(response.parsed_body["candidates"].map { |candidate| candidate["pay_date"] }).to eq([ "2026-12-18" ])

    put "/api/v1/admin/prior_provider_histories/draft", params: { payload: @payload, step: 1 }, as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("draft", "tax_year")).to eq(2026)

    # An explicit later year is still a cross-year start while the switch is off.
    get "/api/v1/admin/prior_provider_histories", params: { tax_year: 2027 }
    expect(response.parsed_body).to include("tax_year" => 2027, "cross_year_blocked" => true)
  end
end
