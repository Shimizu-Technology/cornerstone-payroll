# frozen_string_literal: true

require "rails_helper"
require "csv"

RSpec.describe "Api::V1::Admin::YearEndBox12Classifications", type: :request do
  let(:company) do
    create(:company,
      name: "Pacific Diner LLC",
      ein: "66-7654321",
      filing_contact_name: "Payroll Lead",
      phone: "671-555-0199",
      email: "payroll@example.com",
      address_line1: "100 Beach Rd",
      city: "Tamuning",
      state: "GU",
      zip: "96913")
  end
  let(:admin) { create(:user, company: company, organization: company.organization, role: "admin", name: "Dana Reviewer", email: "dana@example.com") }
  let(:department) { create(:department, company: company) }
  let(:employee) do
    create(:employee,
      company: company,
      department: department,
      first_name: "Sam",
      last_name: "Taitano",
      ssn_encrypted: "123-45-6789",
      address_line1: "200 Palm Ave",
      city: "Tamuning",
      state: "GU",
      zip: "96913")
  end
  let!(:pay_period) do
    create(:pay_period, :committed,
      company: company,
      start_date: Date.new(2026, 9, 1),
      end_date: Date.new(2026, 9, 14),
      pay_date: Date.new(2026, 9, 18))
  end
  let!(:payroll_item) do
    create(:payroll_item,
      company: company,
      pay_period: pay_period,
      employee: employee,
      gross_pay: 1_500.0,
      net_pay: 1_200.0,
      reported_tips: 200.0,
      cash_tips_reported: nil,
      overtime_hours: 5.0,
      qualified_overtime_compensation: nil,
      withholding_tax: 120.0,
      social_security_tax: 93.0,
      employer_social_security_tax: 93.0,
      medicare_tax: 21.75,
      employer_medicare_tax: 21.75,
      fit_taxable_wages: 1_500.0,
      social_security_taxable_wages: 1_300.0,
      social_security_taxable_tips: 200.0,
      medicare_taxable_wages: 1_500.0)
  end

  let(:acting_user) { admin }

  before do
    CompanyAssignment.create!(user: admin, company: company)
    allow_any_instance_of(Api::V1::Admin::YearEndBox12ClassificationsController).to receive(:current_user) { acting_user }
    allow_any_instance_of(Api::V1::Admin::YearEndBox12ClassificationsController).to receive(:current_company_id) { company.id }
  end

  def headers
    { "X-Company-Id" => company.id.to_s }
  end

  it "rejects a review without a source digest and leaves no review or audit entry" do
    classification = {
      tax_year: 2026, employee_id: employee.id, source_scope: "payroll_item", payroll_item_id: payroll_item.id,
      cash_tips_reported: "200.00", classification_method: "pos_tender_reconciliation",
      evidence_reference: "Synthetic point-of-sale review"
    }

    [ classification, classification.merge(expected_source_digest: "  ") ].each do |input|
      expect do
        post "/api/v1/admin/year_end/box12_classifications", params: { classification: input }, headers: headers, as: :json
      end.not_to change(YearEndBox12Classification, :count)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("error")).to eq("expected_source_digest is required. Reload the Box 12 review before saving.")
    end
    expect(AuditLog.where(action: "year_end_box12_classifications#recorded")).to be_empty
  end

  it "lists unresolved sources, records reviewed TP/TT preserving null vs zero, exports CSV preview, and deletes" do
    get "/api/v1/admin/year_end/box12_classifications", params: { year: 2026 }, headers: headers
    expect(response).to have_http_status(:ok), response.body

    data = response.parsed_body.fetch("data")
    expect(data["can_review"]).to be(true)
    expect(data.dig("summary", "unresolved_tip_employees")).to eq(1)
    expect(data.dig("summary", "unresolved_overtime_employees")).to eq(1)
    source = data["employees"].sole["sources"].sole
    expect(source["source_scope"]).to eq("payroll_item")
    expect(source["source_id"]).to eq(payroll_item.id)

    # Save reviewed $0.00 for TP (mandatory service charge booked in Box 7) and leave TT blank (NULL).
    post "/api/v1/admin/year_end/box12_classifications", params: {
      classification: {
        tax_year: 2026,
        employee_id: employee.id,
        source_scope: "payroll_item",
        payroll_item_id: payroll_item.id,
        cash_tips_reported: "0.00",
        qualified_overtime_compensation: "",
        classification_method: "service_charge_wage_reclassification",
        evidence_reference: "=Verified mandatory service charges on POS report",
        expected_source_digest: source["current_source_digest"]
      }
    }, headers: headers
    expect(response).to have_http_status(:ok), response.body

    saved = response.parsed_body.fetch("data")
    expect(saved["cash_tips_reported"]).to eq(0.0)
    expect(saved["qualified_overtime_compensation"]).to be_nil

    # Download CSV preview: preserves "0.00" vs blank "", flags wage-vs-tip correction needed, and sanitizes leading "=".
    get "/api/v1/admin/year_end/box12_classifications/csv_preview", params: { year: 2026 }, headers: headers
    expect(response).to have_http_status(:ok)
    expect(response.media_type).to eq("text/csv")

    parsed_csv = CSV.parse(response.body, headers: true)
    expect(parsed_csv.length).to eq(1)
    csv_row = parsed_csv.first
    expect(csv_row["Reviewed Box 12 TP"]).to eq("0.00")
    expect(csv_row["Reviewed Box 12 TT"]).to eq("")
    expect(csv_row["Wage vs Tip Correction Needed?"]).to eq("Yes")
    expect(csv_row["Evidence Reference"]).to eq("'=Verified mandatory service charges on POS report")

    # Rejects stale digest with 409 Conflict.
    post "/api/v1/admin/year_end/box12_classifications", params: {
      classification: {
        tax_year: 2026,
        employee_id: employee.id,
        source_scope: "payroll_item",
        payroll_item_id: payroll_item.id,
        cash_tips_reported: "0.00",
        qualified_overtime_compensation: "50.00",
        classification_method: "flsa_workweek_recalculation",
        evidence_reference: "Stale digest test",
        expected_source_digest: "0" * 64
      }
    }, headers: headers
    expect(response).to have_http_status(:conflict)

    # Delete classification and verify audit logs were recorded.
    delete "/api/v1/admin/year_end/box12_classifications/#{saved['id']}", headers: headers
    expect(response).to have_http_status(:ok)
    expect(YearEndBox12Classification.count).to eq(0)
    expect(AuditLog.where(action: %w[year_end_box12_classifications#recorded year_end_box12_classifications#removed]).count).to eq(2)
  end

  it "forbids client users from viewing or modifying Box 12 classifications" do
    client_user = create(:user, company: company, organization: company.organization, role: "client")
    allow_any_instance_of(Api::V1::Admin::YearEndBox12ClassificationsController).to receive(:current_user).and_return(client_user)

    get "/api/v1/admin/year_end/box12_classifications", params: { year: 2026 }, headers: headers
    expect(response).to have_http_status(:forbidden)
  end

  it "rejects a historical balance review submitted against a superseded bridge revision with 409 Conflict" do
    fixture = create_historical_filing_source(
      company: company,
      employee: employee,
      pay_date: Date.new(2026, 6, 18),
      gross_pay: 2_000,
      federal_income_tax: 150,
      social_security_tax: 124.0,
      medicare_tax: 29.0,
      employer_social_security_tax: 124.0,
      employer_medicare_tax: 29.0,
      reported_tips: 200
    )
    stale_digest = YearEnd::Box12SourceEvidence.for_historical_balance(fixture[:balance])

    ledger = HistoricalPayroll::Ledger.new(batch: fixture[:batch])
    bridge2 = HistoricalYtdBridge.create!(
      company: company,
      historical_import_batch: fixture[:batch],
      historical_client_bootstrap: fixture[:bridge].historical_client_bootstrap,
      supersedes_historical_ytd_bridge: fixture[:bridge],
      revision: 2,
      status: "applied",
      plan_digest: Digest::SHA256.hexdigest("req-bridge2-#{fixture[:batch].id}"),
      preview_summary: {
        "through_period_end" => fixture[:period].end_date.iso8601,
        "through_pay_date" => fixture[:paycheck].pay_date.iso8601,
        "adjustment_digest" => ledger.adjustment_digest
      },
      reconciliation_summary: { "passed" => true },
      applied_at: 1.minute.from_now,
      applied_by: admin,
      apply_acknowledgement: QuickbooksHistory::YtdBridgeApplyService::ACKNOWLEDGEMENT
    )
    HistoricalEmployeeYtdBalance.create!(
      historical_ytd_bridge: bridge2,
      company: company,
      employee: employee,
      tax_year: 2026,
      through_period_end: fixture[:period].end_date,
      through_pay_date: fixture[:paycheck].pay_date,
      gross_pay: 2_000,
      net_pay: fixture[:balance].net_pay,
      federal_income_tax: 150,
      social_security_tax: 124.0,
      medicare_tax: 29.0,
      employee_taxes: fixture[:balance].employee_taxes,
      pretax_deductions: 0,
      after_tax_deductions: 0,
      non_taxable_pay: 0,
      reported_tips: 200,
      tips_paid_out: 200,
      retirement: 0,
      roth_retirement: 0,
      fit_taxable_wages: 2_000,
      social_security_taxable_wages: 1_800,
      social_security_taxable_tips: 200,
      medicare_taxable_wages: 2_000,
      employer_social_security_tax: 124.0,
      employer_medicare_tax: 29.0,
      employer_taxes: fixture[:balance].employer_taxes,
      source_breakdown: fixture[:balance].source_breakdown
    )

    post "/api/v1/admin/year_end/box12_classifications", params: {
      classification: {
        tax_year: 2026,
        employee_id: employee.id,
        source_scope: "historical_balance",
        historical_employee_ytd_balance_id: fixture[:balance].id,
        cash_tips_reported: "200.00",
        classification_method: "pos_tender_reconciliation",
        evidence_reference: "Whole-balance review against superseded revision 1",
        expected_source_digest: stale_digest
      }
    }, headers: headers
    expect(response).to have_http_status(:conflict), response.body
    expect(response.parsed_body.fetch("error")).to eq("This history was updated — reload and review the current version")
    expect(YearEndBox12Classification.where(source_scope: "historical_balance").count).to eq(0)
  end
end
