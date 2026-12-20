# frozen_string_literal: true

require "rails_helper"

# The first 2027 payroll end to end on the final IRS Pub 15-T (2027) tables:
# import, verify, calculate, approve and commit. Expected paychecks are the
# 2027 examples in docs/tax/2027_TABLES_REVIEW_PACKET.md (Attachment B), which
# the independent auditor recomputed from the same final rows.
RSpec.describe "Golden payroll regression (2027)", type: :request do
  let(:fixtures) { Rails.root.join("spec/fixtures/worksheet_1a") }
  let(:manifest) { JSON.parse(fixtures.join("final_2027.json").read) }
  let(:stand_in_pdf) { "%PDF-1.7\nStand-in for the final IRS Pub 15-T (2027) PDF, which is not committed\n" }
  let!(:organization) { create(:organization, name: "Golden 2027 Firm") }
  let!(:company) do
    create(:company, organization: organization, name: "Golden 2027 Company", pay_frequency: "biweekly", next_check_number: 9000)
  end
  let!(:admin_user) { create(:user, company: company, role: "admin", active: true) }
  let!(:pay_period) do
    create(
      :pay_period,
      company: company,
      start_date: Date.new(2027, 1, 4),
      end_date: Date.new(2027, 1, 17),
      pay_date: Date.new(2027, 1, 22),
      run_purpose: "regular",
      includes_base_salary: true
    )
  end
  # name => [filing status, Step 2 box, annual salary, withholding, SS, Medicare, net].
  # Each case lands on a different amount under any other filing status or Step 2 state.
  let(:expected) do
    {
      "Sky Single" => [ "single", false, 26_000, "36.15", "62.00", "14.50", "887.35" ],
      "Max Married" => [ "married", false, 65_000, "127.08", "155.00", "36.25", "2181.67" ],
      "Tae Twojobs" => [ "single", true, 31_200, "100.77", "74.40", "17.40", "1007.43" ],
      "Hana Household" => [ "head_of_household", false, 52_000, "110.92", "124.00", "29.00", "1736.08" ]
    }
  end
  let!(:employees) do
    expected.each_with_index.to_h do |(name, (status, step2, salary)), index|
      first, last = name.split
      employee = create(
        :employee,
        company: company,
        first_name: first,
        last_name: last,
        ssn_encrypted: "900-82-000#{index}",
        employment_type: "salary",
        salary_type: "annual",
        pay_rate: salary,
        pay_frequency: "biweekly",
        filing_status: status,
        w4_step2_multiple_jobs: step2,
        retirement_rate: 0
      )
      # A 2026 Form W-4 on file carries into 2027, as it will for most staff.
      employee.employee_w4_elections.create!(
        **EmployeeW4Election::DEFAULT_PROFILE_ATTRIBUTES.except(:w4_effective_on),
        filing_status: status, w4_step2_multiple_jobs: step2, w4_form_version: 2026,
        company: company, effective_on: Date.new(2026, 6, 1), w4_signed_on: Date.new(2026, 6, 1),
        source: "staff", reason: "Synthetic W-4"
      )
      [ name, employee ]
    end
  end

  before do
    if manifest["placeholder"]
      skip "Waiting for the final IRS Pub 15-T (2027). Fill final_2027.json (see spec/fixtures/worksheet_1a/README.md)."
    end

    data = manifest.merge("source" => manifest.fetch("source").merge("sha256" => Digest::SHA256.hexdigest(stand_in_pdf)))
    importer = Worksheet1aImport.new(data.to_json, source_pdf: stand_in_pdf)
    config = importer.apply!(approved_manifest_sha256: importer.dry_run.fetch(:manifest_sha256), imported_by: create(:user, role: "accountant").id)
    config.verify!(actor: create(:user, role: "admin"), source_note: "Golden 2027 payroll", reviewed_digest: config.review_digest)

    allow_any_instance_of(Api::V1::Admin::PayPeriodsController).to receive(:current_company_id).and_return(company.id)
    allow_any_instance_of(Api::V1::Admin::PayPeriodsController).to receive(:current_user).and_return(admin_user)
    allow_any_instance_of(Api::V1::Admin::PayPeriodsController).to receive(:current_user_id).and_return(admin_user.id)
  end

  it "calculates, approves and commits the first 2027 paychecks to the cent" do
    post "/api/v1/admin/pay_periods/#{pay_period.id}/run_payroll", params: {
      employee_ids: employees.values.map(&:id),
      hours: employees.values.to_h { |employee| [ employee.id.to_s, { regular: 0, overtime: 0 } ] }
    }
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("results", "errors")).to be_empty

    post "/api/v1/admin/pay_periods/#{pay_period.id}/approve"
    expect(response).to have_http_status(:ok)
    post "/api/v1/admin/pay_periods/#{pay_period.id}/commit"
    expect(response).to have_http_status(:ok)
    expect(pay_period.reload).to be_committed

    items = pay_period.payroll_items.includes(:employee).index_by { |item| item.employee.full_name }
    expect(items.keys).to match_array(expected.keys)
    expected.each do |name, (_status, _step2, salary, withholding, social_security, medicare, net)|
      item = items.fetch(name)
      gross = (salary / 26.0).round(2)

      expect(item.gross_pay.to_d).to eq(gross.to_d), name
      expect(item.withholding_tax.to_d).to eq(withholding.to_d), "#{name} withholding"
      expect(item.social_security_tax.to_d).to eq(social_security.to_d), "#{name} social security"
      expect(item.medicare_tax.to_d).to eq(medicare.to_d), "#{name} medicare"
      expect(item.net_pay.to_d).to eq(net.to_d), "#{name} net"

      ytd = EmployeeYtdTotal.find_by!(employee: item.employee, year: 2027)
      expect(ytd.withholding_tax.to_d).to eq(withholding.to_d), "#{name} 2027 YTD withholding"
      expect(ytd.social_security_tax.to_d).to eq(social_security.to_d), "#{name} 2027 YTD social security"
    end

    company_ytd = CompanyYtdTotal.find_by!(company: company, year: 2027)
    expect(company_ytd.gross_pay.to_d).to eq("6700.00".to_d)
    expect(company_ytd.withholding_tax.to_d).to eq("374.92".to_d)
    expect(company_ytd.net_pay.to_d).to eq("5812.53".to_d)
  end
end
