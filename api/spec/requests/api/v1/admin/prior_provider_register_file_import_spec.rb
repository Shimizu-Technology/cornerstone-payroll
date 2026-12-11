# frozen_string_literal: true

require "rails_helper"

# p3.04 (#871): the Register CSV template and the staged register importer.
RSpec.describe "Api::V1::Admin::PriorProviderHistories register file import", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:path) { "/api/v1/admin/prior_provider_histories" }

  before do
    ActiveJob::Base.queue_adapter = :test
    travel_to(Time.utc(2026, 12, 10, 2))
    @company, @admin, @employees, _runs, _payload = history_fixture(period_count: 0, year: 2027, ss_wage_base: 192_300)
    # A live client with committed 2026 payroll importing its 2027 fallback register.
    commit_native_run!(@company, @admin, @employees, start_date: Date.new(2026, 12, 1), end_date: Date.new(2026, 12, 14), pay_date: Date.new(2026, 12, 18))
    travel_to(Time.utc(2027, 2, 10, 2))
    @accountant = create(:user, company: @company, organization: @company.organization, role: "accountant")
    CompanyAssignment.create!(user: @accountant, company: @company, granted_by: @admin)
    @actor = @accountant
    allow_any_instance_of(Api::V1::Admin::PriorProviderHistoriesController).to receive(:current_user) { @actor }
    allow_any_instance_of(Api::V1::Admin::PriorProviderHistoriesController).to receive(:current_company_id) { @company.id }
  end

  after { travel_back }

  def import(content, extension, tax_year: 2027, lock_version: nil)
    post "#{path}/import_register", params: { file: register_upload(content, extension), tax_year: tax_year, lock_version: lock_version, step: 0 }.compact
  end

  def staged_payload
    PriorProviderHistoryDraft.find_by!(company: @company, tax_year: 2027).payload
  end

  def roster_rows
    @employees.map { |employee| template_row(name: employee.full_name, ssn: employee.ssn_last_four) }
  end

  # The operator's explicit confirmations after reviewing the staged import.
  def confirmed(payload, &fill)
    payload = payload.deep_dup
    payload["periods"].each { |period| period["paychecks"].each { |check| fill&.call(check) } }
    payload.merge("provider_name" => "Previous Payroll Provider", "complete_history_confirmed" => true, "same_employer_confirmed" => true,
      "identities" => @employees.to_h { |employee| [ employee.id.to_s, { "source_name" => employee.full_name, "ssn_last4" => employee.ssn_last_four } ] })
  end

  it "serves the Register CSV template only to payroll staff with register import on" do
    get "#{path}/register_template"
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["error"]).to eq(PriorProviderHistory::RegisterImport::SWITCH_OFF_ERROR)

    register_import_on!(@company, @admin)
    get "#{path}/register_template"
    expect(response).to have_http_status(:ok)
    expect(response.media_type).to eq("text/csv")
    expect(response.headers["Content-Disposition"]).to include("attachment", PriorProviderHistory::RegisterTemplate::FILENAME)
    expect(CSV.parse_line(response.body)).to eq(PriorProviderHistory::RegisterTemplate::COLUMNS)

    [ "client", "employee" ].each do |role|
      @actor = create(:user, company: @company, organization: @company.organization, role: role)
      get "#{path}/register_template"
      expect(response).to have_http_status(:forbidden), role
      import(template_csv(roster_rows), ".csv")
      expect(response).to have_http_status(:forbidden), role
    end
  end

  it "refuses imports while register import is off" do
    import(template_csv(roster_rows), ".csv")
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["error"]).to eq(PriorProviderHistory::RegisterImport::SWITCH_OFF_ERROR)
    expect(PriorProviderHistoryDraft.where(company: @company)).to be_empty
  end

  it "stages a filled template matched on SSN last four and name, which Plan accepts, and refuses a one-cent register mismatch" do
    register_import_on!(@company, @admin)
    rows = roster_rows.map { |row| row.merge("register_net_pay" => "4941.00", "register_gross_pay" => "6000.00") }
    import(template_csv(rows), ".csv")
    expect(response).to have_http_status(:ok), response.body

    draft = response.parsed_body.fetch("draft")
    expect(draft).to include("tax_year" => 2027, "step" => 0)
    payload = draft.fetch("payload")
    metadata = payload.fetch("register_import")
    expect(metadata).to include("format" => "cornerstone_register_csv", "format_label" => "Cornerstone Register CSV", "period_count" => 1,
      "paycheck_count" => 3, "employee_count" => 3, "missing_columns" => [], "missing_fields" => [], "unmatched_employees" => [])
    expect(metadata["register_tieout"]).to include("source" => "register_columns", "status" => "matched", "unchecked" => [], "applied_to_pay_date" => false)
    expect(metadata["register_tieout"]["checked"]).to contain_exactly({ "pay_date" => "2027-01-15", "field" => "gross_pay" }, { "pay_date" => "2027-01-15", "field" => "net_pay" })
    expect(metadata).to include("ssn_missing_count" => 0, "left_out_employees" => [])
    period = payload.fetch("periods").first
    expect(period).to include("pay_date" => "2027-01-15", "register_totals" => { "gross_pay" => "6000.00", "net_pay" => "4941.00" }, "register_totals_source" => "file")
    expect(period.fetch("source_reference")).to eq("synthetic-register.csv — paid 2027-01-15")
    expect(period.fetch("paychecks").map { |check| check["employee_id"] }).to match_array(@employees.map(&:id))
    # Identities and the recording statements stay the operator's to confirm.
    expect(payload).to include("identities" => {}, "complete_history_confirmed" => false, "same_employer_confirmed" => false, "takeover_on" => "2027-01-16")
    expect(AuditLog.where(action: "prior_provider_histories#import_register", company_id: @company.id).count).to eq(1)

    ready = confirmed(payload)
    ready["periods"].first["register_totals"] = PriorProviderHistory::Amounts.totals(ready["periods"].first["paychecks"]).slice(*PriorProviderHistory::Amounts::REGISTER_FIELDS)
    post "#{path}/preview", params: { payload: ready }, as: :json
    expect(response.parsed_body["ready"]).to be(true), response.body

    ready["periods"].first["register_totals"]["net_pay"] = "4940.99"
    post "#{path}/preview", params: { payload: ready }, as: :json
    expect(response.parsed_body["ready"]).to be(false)
    expect(response.parsed_body["errors"].join).to include("register net pay mismatch (register 4940.99, paychecks 4941.0)")
  end

  it "stages a QuickBooks export with its missing fields left blank, never zero, until the operator confirms them" do
    register_import_on!(@company, @admin)
    names = @employees.map { |employee| "#{employee.last_name}, #{employee.first_name}" }
    import(quickbooks_xlsx(names), ".xlsx")
    expect(response).to have_http_status(:ok), response.body

    payload = response.parsed_body.dig("draft", "payload")
    metadata = payload.fetch("register_import")
    expect(metadata).to include("format" => "quickbooks_payroll_register", "format_label" => "QuickBooks Payroll Register", "paycheck_count" => 3)
    expect(metadata["missing_columns"]).to include("ssn_last4", "fit_taxable_wages", "social_security_taxable_wages", "medicare_taxable_wages",
      "additional_medicare_taxable_wages", "social_security_taxable_tips", "reported_tips", "retirement")
    expect(metadata["review_warnings"]).to include(a_string_including("was matched by name only; confirm the SSN last four in Employees"))
    expect(metadata["register_tieout"]).to include("source" => "total_row", "status" => "matched", "unchecked" => [], "applied_to_pay_date" => true)
    expect(metadata["ssn_missing_count"]).to eq(3)
    expect(payload).to include("provider_name" => "QuickBooks Payroll")
    check = payload.dig("periods", 0, "paychecks", 0)
    expect(check).to include("gross_pay" => "2000.00", "federal_income_tax" => "200.00", "net_pay" => "1647.00",
      "fit_taxable_wages" => "", "medicare_taxable_wages" => "", "reported_tips" => "", "loans" => "")
    expect(check["source_employee_name"]).to eq(@employees.find { |employee| employee.id == check["employee_id"] }.full_name)
    expect(payload.dig("periods", 0, "register_totals")).to include("gross_pay" => "6000.00", "net_pay" => "4941.00", "employer_taxes" => "459.00")

    post "#{path}/preview", params: { payload: confirmed(payload) }, as: :json
    expect(response.parsed_body["ready"]).to be(false)
    expect(response.parsed_body["errors"].join).to include("requires a nonnegative amount with at most two decimals (confirm zero explicitly)")

    filled = confirmed(payload) do |paycheck|
      PriorProviderHistory::Amounts::FIELDS.each { |field| paycheck[field] = "0.00" if paycheck[field] == "" }
      %w[fit_taxable_wages social_security_taxable_wages medicare_taxable_wages].each { |field| paycheck[field] = "2000.00" }
    end
    post "#{path}/preview", params: { payload: filled }, as: :json
    expect(response.parsed_body["ready"]).to be(true), response.body
  end

  it "holds unmatched employees for the operator and refuses recording or confirming registers until they're resolved" do
    register_import_on!(@company, @admin)
    names = [ "#{@employees.first.last_name}, #{@employees.first.first_name}", "Stranger, Pat" ]
    import(quickbooks_csv(names), ".csv")
    expect(response).to have_http_status(:ok), response.body

    payload = response.parsed_body.dig("draft", "payload")
    unmatched = payload.dig("register_import", "unmatched_employees")
    expect(unmatched.size).to eq(1)
    expect(unmatched.first).to include("source_name" => "Stranger, Pat", "reason" => "No employee here has this name", "candidate_employee_ids" => [])
    expect(unmatched.first["rows"].first).to include("pay_date" => "2027-01-15")
    expect(unmatched.first["rows"].first["paycheck"]).to include("gross_pay" => "2000.00", "source_employee_name" => "Stranger, Pat")
    expect(unmatched.first["rows"].first["paycheck"]).not_to have_key("employee_id")
    expect(payload.dig("periods", 0, "paychecks").size).to eq(1)

    post "#{path}/preview", params: { payload: confirmed(payload) }, as: :json
    expect(response.parsed_body["errors"]).to include(PriorProviderHistory::RegisterImport.unmatched_error(1))
    # The unmatched list is server-owned: a payload that drops it changes nothing.
    tampered = confirmed(payload).except("register_import")
    post "#{path}/preview", params: { payload: tampered }, as: :json
    expect(response.parsed_body["errors"]).to include(PriorProviderHistory::RegisterImport.unmatched_error(1))
    draft = PriorProviderHistoryDraft.find_by!(company: @company, tax_year: 2027)
    put "#{path}/draft", params: { payload: tampered, step: 1, lock_version: draft.lock_version, tax_year: 2027 }, as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("draft", "payload", "register_import", "unmatched_employees").size).to eq(1)

    draft.reload
    post "#{path}/draft/confirm_registers", params: { payload: payload, lock_version: draft.lock_version, tax_year: 2027, register_name: "Register",
      acknowledgement: PriorProviderHistory::RegisterConfirmation::ACKNOWLEDGEMENT, confirmed: { period_count: 1, paycheck_count: 1, gross_pay: "2000.00", net_pay: "1647.00" } }, as: :json
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["error"]).to eq(PriorProviderHistory::RegisterImport.unmatched_error(1))
  end

  it "adds or leaves out unmatched employees only through the server, refusing stale versions and duplicate pay dates" do
    register_import_on!(@company, @admin)
    first = @employees.first
    import(quickbooks_csv([ "#{first.last_name}, #{first.first_name}", "Stranger, Pat", "Visitor, Lee" ]), ".csv")
    draft = response.parsed_body.fetch("draft")
    keys = draft.dig("payload", "register_import", "unmatched_employees").to_h { |entry| [ entry["source_name"], entry["source_key"] ] }
    resolve = lambda do |key, resolution, lock_version, employee_id = nil|
      post "#{path}/draft/resolve_unmatched", params: { tax_year: 2027, lock_version: lock_version, source_key: key, resolution: resolution, employee_id: employee_id }.compact, as: :json
    end

    resolve.call(keys.fetch("Stranger, Pat"), "add", draft["lock_version"], first.id)
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["error"]).to eq("#{first.full_name} already has a paycheck on 2027-01-15. Choose another employee, or check the register")
    resolve.call(keys.fetch("Stranger, Pat"), "add", draft["lock_version"] + 1, @employees.second.id)
    expect(response).to have_http_status(:conflict)

    resolve.call(keys.fetch("Stranger, Pat"), "add", draft["lock_version"], @employees.second.id)
    expect(response).to have_http_status(:ok), response.body
    draft = response.parsed_body.fetch("draft")
    check = draft.dig("payload", "periods", 0, "paychecks").find { |row| row["employee_id"] == @employees.second.id }
    expect(check).to include("source_employee_name" => @employees.second.full_name, "provider_source_name" => "Stranger, Pat", "gross_pay" => "2000.00")

    resolve.call(keys.fetch("Visitor, Lee"), "leave_out", draft["lock_version"])
    expect(response).to have_http_status(:ok), response.body
    metadata = response.parsed_body.dig("draft", "payload", "register_import")
    expect(metadata["unmatched_employees"]).to eq([])
    expect(metadata["left_out_employees"]).to contain_exactly(a_hash_including("source_name" => "Visitor, Lee", "paycheck_count" => 1, "gross_pay" => "2000.00", "left_out_by_name" => @accountant.name))
    expect(AuditLog.where(company_id: @company.id, action: %w[prior_provider_histories#add_register_employee prior_provider_histories#leave_out_register_employee]).count).to eq(2)

    resolve.call(keys.fetch("Visitor, Lee"), "leave_out", response.parsed_body.dig("draft", "lock_version"))
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["error"]).to eq(PriorProviderHistory::RegisterImportResolution::GONE_ERROR)
  end

  it "starts employee confirmations over when a register is imported again" do
    register_import_on!(@company, @admin)
    import(template_csv(roster_rows), ".csv")
    draft = response.parsed_body.fetch("draft")
    confirmed_payload = confirmed(draft.fetch("payload"))
    put "#{path}/draft", params: { payload: confirmed_payload, step: 1, lock_version: draft["lock_version"], tax_year: 2027 }, as: :json
    expect(response.parsed_body.dig("draft", "payload", "identities").size).to eq(3)

    import(template_csv(roster_rows.first(2)), ".csv", lock_version: response.parsed_body.dig("draft", "lock_version"))
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("draft", "payload")).to include("identities" => {}, "complete_history_confirmed" => false, "provider_name" => "Previous Payroll Provider")
  end

  it "keeps the draft's optimistic lock and the strict tax year" do
    register_import_on!(@company, @admin)
    import(template_csv(roster_rows), ".csv")
    version = response.parsed_body.dig("draft", "lock_version")

    import(template_csv(roster_rows), ".csv")
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body["error"]).to include("saved newer changes. Reload before importing.")
    import(template_csv(roster_rows), ".csv", lock_version: version + 1)
    expect(response).to have_http_status(:conflict)
    import(template_csv(roster_rows.first(2)), ".csv", lock_version: version)
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("draft", "lock_version")).to eq(version + 1)
    expect(response.parsed_body.dig("draft", "payload", "register_import", "paycheck_count")).to eq(2)

    PriorProviderHistoryDraft.where(company: @company).delete_all
    import(template_csv(roster_rows), ".csv", lock_version: version + 1)
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body["error"]).to eq("The saved draft was removed. Reload before importing.")

    import(template_csv(roster_rows), ".csv", tax_year: 2026)
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["error"]).to eq("The register’s pay dates are in 2027, not 2026. Choose 2027 or upload the 2026 register")
    rows = roster_rows + [ template_row(name: @employees.first.full_name, ssn: @employees.first.ssn_last_four, start_date: "2026-12-15", end_date: "2026-12-28", pay_date: "2026-12-31") ]
    import(template_csv(rows), ".csv")
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["error"]).to eq("The register has pay dates in 2026 and 2027. Import one tax year at a time")
    expect(PriorProviderHistoryDraft.where(company: @company)).to be_empty
  end

  it "returns each problem in a refused upload and stages nothing" do
    register_import_on!(@company, @admin)
    rows = roster_rows
    rows[1] = rows[1].merge("net_pay" => "=1647")
    import(template_csv(rows), ".csv")
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body).to include("error" => "1 problem in the register file. Fix it and upload the file again",
      "problems" => [ "Row 3 net_pay looks like a formula. Enter a plain amount like 1234.56" ])

    import(quickbooks_csv([ "#{@employees.first.last_name}, #{@employees.first.first_name}" ], total: :off_by_a_cent), ".csv")
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["problems"]).to eq([ "Net pay: Total row 1646.99, paycheck rows 1647.00 (difference -0.01)" ])

    import(zip_bomb_xlsx, ".xlsx")
    expect(response).to have_http_status(:unprocessable_entity)
    expect(PriorProviderHistoryDraft.where(company: @company)).to be_empty
  end

  it "leaves the other tax year's payroll, history and draft untouched" do
    register_import_on!(@company, @admin)
    other_draft = PriorProviderHistoryDraft.create!(company: @company, tax_year: 2026, step: 1, updated_by: @admin, payload: { "tax_year" => 2026, "periods" => [] })
    other_draft_before = other_draft.attributes.except("updated_at")
    before = tax_year_snapshot(@company, 2026)

    import(template_csv(roster_rows), ".csv")
    expect(response).to have_http_status(:ok), response.body

    expect(tax_year_snapshot(@company, 2026)).to eq(before)
    expect(other_draft.reload.attributes.except("updated_at")).to eq(other_draft_before)
    expect(other_draft.payload).to eq("tax_year" => 2026, "periods" => [])
    expect(PriorProviderHistoryDraft.where(company: @company).pluck(:tax_year)).to contain_exactly(2026, 2027)
  end

  it "refuses changing a period's pay_date while unmatched paychecks are held for it, while allowing unrelated draft edits" do
    register_import_on!(@company, @admin)
    rows = [
      template_row(name: @employees.first.full_name, ssn: @employees.first.ssn_last_four),
      template_row(name: "Stranger, Pat", ssn: "9999")
    ]
    import(template_csv(rows), ".csv")
    expect(response).to have_http_status(:ok), response.body
    draft = response.parsed_body.fetch("draft")

    edited_provider = draft.fetch("payload").deep_dup
    edited_provider["provider_name"] = "Updated Provider"
    put "#{path}/draft",
      params: { payload: edited_provider, step: 0, tax_year: 2027, lock_version: draft.fetch("lock_version") }, as: :json
    expect(response).to have_http_status(:ok), response.body
    draft = response.parsed_body.fetch("draft")

    changed_date = draft.fetch("payload").deep_dup
    changed_date["periods"][0]["pay_date"] = "2027-01-16"
    put "#{path}/draft",
      params: { payload: changed_date, step: 0, tax_year: 2027, lock_version: draft.fetch("lock_version") }, as: :json
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["error"]).to eq("Resolve the unmatched employees for 2027-01-15 before changing its pay date")
  end

  it "stages multiple held same-period paychecks for one unmatched employee with a combine warning, and splits ambiguous same-name rows" do
    register_import_on!(@company, @admin)
    # Part 1: one unmatched employee with an established SSN and two checks on the same pay date.
    rows = [
      template_row(name: @employees.first.full_name, ssn: @employees.first.ssn_last_four),
      template_row(name: "Stranger, Pat", ssn: "9999", overrides: { "provider_payment_reference" => "CHK-1" }),
      template_row(name: "Stranger, Pat", ssn: "9999", overrides: { "provider_payment_reference" => "CHK-2" })
    ]
    import(template_csv(rows), ".csv")
    expect(response).to have_http_status(:ok), response.body
    draft = response.parsed_body.fetch("draft")
    unmatched = draft.dig("payload", "register_import", "unmatched_employees")
    expect(unmatched.size).to eq(1)
    expect(unmatched.first.fetch("rows").size).to eq(2)

    # Choosing an employee who ALREADY has a paycheck on that date is still refused.
    post "#{path}/draft/resolve_unmatched",
      params: { tax_year: 2027, lock_version: draft.fetch("lock_version"), source_key: unmatched.first.fetch("source_key"),
        resolution: "add", employee_id: @employees.first.id }, as: :json
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["error"]).to include("already has a paycheck on 2027-01-15")

    # Choosing another employee stages both checks and records the combine warning.
    post "#{path}/draft/resolve_unmatched",
      params: { tax_year: 2027, lock_version: draft.fetch("lock_version"), source_key: unmatched.first.fetch("source_key"),
        resolution: "add", employee_id: @employees.second.id }, as: :json
    expect(response).to have_http_status(:ok), response.body
    updated = response.parsed_body.fetch("draft")
    staged_for_second = updated.dig("payload", "periods", 0, "paychecks").select { |c| c["employee_id"] == @employees.second.id }
    expect(staged_for_second.size).to eq(2)
    expect(updated.dig("payload", "register_import", "review_warnings"))
      .to include("#{@employees.second.full_name} has 2 paychecks on 2027-01-15; combine them into one before recording")

    # Part 2: two same-name employees without SSN last four in the same period get separate entries.
    alex_one = create(:employee, company: @company, first_name: "Alex", last_name: "Lee", ssn_encrypted: "900-01-4401")
    alex_two = create(:employee, company: @company, first_name: "Alex", last_name: "Lee", ssn_encrypted: "900-01-4402")
    same_name_rows = [
      template_row(name: "Alex Lee", ssn: "", overrides: { "provider_payment_reference" => "A1" }),
      template_row(name: "Alex Lee", ssn: "", overrides: { "provider_payment_reference" => "A2" })
    ]
    import(template_csv(same_name_rows), ".csv", lock_version: updated.fetch("lock_version"))
    expect(response).to have_http_status(:ok), response.body
    split_draft = response.parsed_body.fetch("draft")
    entries = split_draft.dig("payload", "register_import", "unmatched_employees")
    expect(entries.size).to eq(2)
    expect(entries.map { |entry| entry.fetch("source_key") }.uniq.size).to eq(2)

    post "#{path}/draft/resolve_unmatched",
      params: { tax_year: 2027, lock_version: split_draft.fetch("lock_version"), source_key: entries[0].fetch("source_key"),
        resolution: "add", employee_id: alex_one.id }, as: :json
    expect(response).to have_http_status(:ok), response.body
    split_draft = response.parsed_body.fetch("draft")

    post "#{path}/draft/resolve_unmatched",
      params: { tax_year: 2027, lock_version: split_draft.fetch("lock_version"), source_key: entries[1].fetch("source_key"),
        resolution: "add", employee_id: alex_two.id }, as: :json
    expect(response).to have_http_status(:ok), response.body
    final_checks = response.parsed_body.dig("draft", "payload", "periods", 0, "paychecks")
    expect(final_checks.map { |check| check["employee_id"] }).to contain_exactly(alex_one.id, alex_two.id)
  end
end
