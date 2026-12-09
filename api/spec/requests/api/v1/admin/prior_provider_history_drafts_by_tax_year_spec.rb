# frozen_string_literal: true

require "rails_helper"

# p3.02 (#867): each tax year stages its own prior-provider draft, so saving,
# confirming, recording or discarding one year never touches another year's.
# Staging a year other than the client's payroll year is a cross-year start,
# which needs payroll.register_import since p3.03 (#869).
RSpec.describe "Prior-provider history drafts by tax year", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  around { |example| travel_to(Time.utc(2026, 11, 2, 2)) { example.run } }

  let(:path) { "/api/v1/admin/prior_provider_histories/draft" }

  before do
    @company, @admin, @employees, @runs, @payload = history_fixture(period_count: 1)
    @earlier = @payload.merge("tax_year" => 2025, "takeover_on" => "2025-11-01", "provider_name" => "Earlier Provider", "periods" => [])
    register_import_on!(@company, @admin)
    allow_any_instance_of(Api::V1::Admin::PriorProviderHistoriesController).to receive(:current_user) { @admin }
    allow_any_instance_of(Api::V1::Admin::PriorProviderHistoriesController).to receive(:current_company_id) { @company.id }
  end

  after do
    HistoricalImportSourceFile.where(company: @company).find_each { |file| R2StorageService.new.delete(file.storage_key) }
  end

  def save(payload, **params)
    put path, params: { payload: payload, step: 1, **params }.compact, as: :json
    response.parsed_body["draft"]
  end

  def drafts
    PriorProviderHistoryDraft.where(company: @company).order(:tax_year)
  end

  it "stages one draft per tax year and loads either one" do
    current = save(@payload)
    expect(response).to have_http_status(:ok), response.body
    expect(current).to include("tax_year" => 2026)
    earlier = save(@earlier, tax_year: 2025)
    expect(response).to have_http_status(:ok), response.body
    expect(earlier).to include("tax_year" => 2025)
    expect(drafts.pluck(:tax_year)).to eq([ 2025, 2026 ])

    get "/api/v1/admin/prior_provider_histories", params: { tax_year: 2026 }
    expect(response.parsed_body.dig("draft", "payload", "provider_name")).to eq("Previous Payroll Provider")
    expect(response.parsed_body["drafts"].map { |row| row["tax_year"] }).to eq([ 2025, 2026 ])
    get "/api/v1/admin/prior_provider_histories"
    expect(response.parsed_body.dig("draft", "tax_year")).to eq(2025)

    # A single-year caller (no tax year) edits the payload year's draft only.
    save(@payload.merge("provider_name" => "Renamed"), lock_version: current.fetch("lock_version"))
    expect(response).to have_http_status(:ok), response.body
    expect(drafts.map { |draft| draft.payload["provider_name"] }).to eq([ "Earlier Provider", "Renamed" ])
  end

  it "moves a single-year draft with its payload year and refuses to overwrite another year's draft" do
    first = save(@payload)
    moved = save(@payload.merge("tax_year" => 2025, "takeover_on" => "2025-11-01"), lock_version: first.fetch("lock_version"))
    expect(response).to have_http_status(:ok), response.body
    expect(moved).to include("tax_year" => 2025)
    expect(drafts.pluck(:tax_year)).to eq([ 2025 ])

    second = save(@payload, tax_year: 2026)
    expect(response).to have_http_status(:ok), response.body
    save(@payload.merge("tax_year" => 2025, "takeover_on" => "2025-11-01"), tax_year: 2026, lock_version: second.fetch("lock_version"))
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body["error"]).to include("A draft for 2025 is already saved")
    expect(drafts.pluck(:tax_year)).to eq([ 2025, 2026 ])
  end

  it "discards only the named year's draft and will not guess between years" do
    save(@payload)
    save(@earlier, tax_year: 2025)

    delete path
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["error"]).to eq("Choose which tax year's draft to discard")
    expect(drafts.pluck(:tax_year)).to eq([ 2025, 2026 ])

    delete path, params: { tax_year: 2025 }
    expect(response).to have_http_status(:no_content)
    expect(drafts.pluck(:tax_year)).to eq([ 2026 ])

    # With one draft left, a single-year caller discards it as before.
    delete path
    expect(response).to have_http_status(:no_content)
    expect(drafts).to be_empty
  end

  it "confirms and records one year's draft while keeping another year's staged draft" do
    current = save(@payload)
    earlier = save(@earlier, tax_year: 2025)
    totals = PriorProviderHistory::Amounts.totals(@payload["periods"].flat_map { |period| period["paychecks"] })
    post "#{path}/confirm_registers", params: {
      payload: @payload, step: 2, tax_year: 2026, lock_version: current.fetch("lock_version"), register_name: "Paid register 2026",
      acknowledgement: PriorProviderHistory::RegisterConfirmation::ACKNOWLEDGEMENT,
      confirmed: { period_count: 1, paycheck_count: 3, gross_pay: PriorProviderHistory::RegisterConfirmation.money_string(totals["gross_pay"]),
        net_pay: PriorProviderHistory::RegisterConfirmation.money_string(totals["net_pay"]) }
    }, as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("draft", "tax_year")).to eq(2026)
    expect(drafts.find_by!(tax_year: 2025).lock_version).to eq(earlier.fetch("lock_version"))

    onboarding = convert_history(@company, @admin, drafts.find_by!(tax_year: 2026).payload.except(PriorProviderHistory::RegisterConfirmation::ATTESTATIONS_KEY))
    expect(onboarding.evidence.fetch(PriorProviderHistory::RegisterConfirmation::ATTESTATIONS_KEY).sole).to include("register_name" => "Paid register 2026")
    expect(drafts.pluck(:tax_year)).to eq([ 2025 ])
    expect(drafts.sole.payload).to include("provider_name" => "Earlier Provider")
  end

  it "records the named draft when its takeover year changed after the last save" do
    key = PriorProviderHistory::RegisterConfirmation::ATTESTATIONS_KEY
    save(@payload.merge("tax_year" => 2025, "takeover_on" => "2025-11-01"))
    staged = drafts.find_by!(tax_year: 2025)
    staged.update_columns(payload: staged.payload.merge(key => [ { "register_name" => "Register attested before the year change" } ]))
    save(@earlier.merge("tax_year" => 2024, "takeover_on" => "2024-11-01"), tax_year: 2024)

    plan = PriorProviderHistory::Plan.new(company: @company, payload: @payload).call
    post "/api/v1/admin/prior_provider_histories", params: { payload: JSON.generate(@payload), preview_digest: plan.digest,
      idempotency_key: "year-changed-before-save", files: [ history_upload ], tax_year: 2025,
      acknowledgement: PriorProviderHistory::Conversion::ACKNOWLEDGEMENT }
    expect(response).to have_http_status(:created), response.body

    onboarding = PriorProviderHistoryOnboarding.find(response.parsed_body.dig("onboarding", "id"))
    expect(onboarding.tax_year).to eq(2026)
    expect(onboarding.evidence.fetch(key).sole).to include("register_name" => "Register attested before the year change")
    expect(drafts.pluck(:tax_year)).to eq([ 2024 ])
  end

  it "falls back to the client's sole draft when tax_year is omitted, and refuses a missing explicit tax_year" do
    key = PriorProviderHistory::RegisterConfirmation::ATTESTATIONS_KEY
    save(@payload.merge("tax_year" => 2025, "takeover_on" => "2025-11-01"))
    staged = drafts.find_by!(tax_year: 2025)
    staged.update_columns(payload: staged.payload.merge(key => [ { "register_name" => "Sole draft attestation" } ]))

    plan = PriorProviderHistory::Plan.new(company: @company, payload: @payload).call
    post "/api/v1/admin/prior_provider_histories", params: { payload: JSON.generate(@payload), preview_digest: plan.digest,
      idempotency_key: "missing-explicit-draft", files: [ history_upload ], tax_year: 2024,
      acknowledgement: PriorProviderHistory::Conversion::ACKNOWLEDGEMENT }
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["error"]).to include("saved draft for 2024 is no longer available")
    expect(PriorProviderHistoryOnboarding.where(company: @company)).to be_empty
    expect(drafts.pluck(:tax_year)).to eq([ 2025 ])

    post "/api/v1/admin/prior_provider_histories", params: { payload: JSON.generate(@payload), preview_digest: plan.digest,
      idempotency_key: "sole-draft-fallback", files: [ history_upload ],
      acknowledgement: PriorProviderHistory::Conversion::ACKNOWLEDGEMENT }
    expect(response).to have_http_status(:created), response.body

    onboarding = PriorProviderHistoryOnboarding.find(response.parsed_body.dig("onboarding", "id"))
    expect(onboarding.tax_year).to eq(2026)
    expect(onboarding.evidence.fetch(key).sole).to include("register_name" => "Sole draft attestation")
    expect(drafts).to be_empty
  end
end
