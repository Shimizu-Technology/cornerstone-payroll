# frozen_string_literal: true

require "rails_helper"

RSpec.describe "PayrollFilingRecord reader contracts with multi-attempt original chains and amendments" do
  let(:company) { create(:company) }
  let(:actor) { create(:user, company: company, organization: company.organization, role: "admin") }

  def create_original(filing_type:, tax_year: 2026, quarter: nil, agency: nil, **extra)
    default_agency = if quarter.present?
      ""
    elsif filing_type == "form_1099_nec"
      "drt"
    else
      agency || "ssa"
    end
    PayrollFilingRecord.create!(
      company: company,
      filing_type: filing_type,
      tax_year: tax_year,
      quarter: quarter,
      agency: agency.nil? ? default_agency : agency,
      filing_kind: "original",
      sequence_number: 1,
      lineage_preserved: true,
      status: "submitted",
      submitted_at: 2.hours.ago,
      confirmation_number: "CONF-#{SecureRandom.hex(3)}",
      source_fingerprint: "a" * 64,
      **extra
    )
  end

  def create_amendment(filing_type:, tax_year: 2026, quarter: nil, agency: nil, supersedes: nil, **extra)
    default_agency = if quarter.present?
      ""
    elsif filing_type == "form_1099_nec"
      "drt"
    else
      agency || "ssa"
    end
    PayrollFilingRecord.create!(
      company: company,
      filing_type: filing_type,
      tax_year: tax_year,
      quarter: quarter,
      agency: agency.nil? ? default_agency : agency,
      filing_kind: "amendment",
      sequence_number: 1,
      lineage_preserved: true,
      supersedes_filing_record: supersedes,
      effective_baseline_filing_record: supersedes,
      external_original_reference: supersedes ? nil : { provider_label: "Prior Provider", confirmation_number: "EXT-1", original_filed_on: "2026-07-15" },
      status: "submitted",
      submitted_at: 1.hour.ago,
      confirmation_number: "AMEND-#{SecureRandom.hex(3)}",
      source_fingerprint: "b" * 64,
      **extra
    )
  end

  describe "1. YearEnd::FilingProgress" do
    before do
      create(:payroll_filing_responsibility, :annual, company: company, tax_year: 2026, filing_type: "w2_gu", responsible_party: "cornerstone", source_cutoff_date: nil)
      create(:payroll_filing_responsibility, :annual, company: company, tax_year: 2026, filing_type: "form_1099", responsible_party: "cornerstone", source_cutoff_date: nil)
    end

    it "prefers active non-rejected original over rejected/superseded attempt #1, ignores amendments, and falls back to latest original when no active replacement exists" do
      # SSA: Attempt #1 rejected/superseded + Attempt #2 accepted + submitted Amendment #1
      ssa_attempt1 = create_original(filing_type: "w2_gu_w3_ss", agency: "ssa", status: "rejected", resolved_at: 3.hours.ago, confirmation_number: "SSA-1")
      ssa_attempt1.update!(superseded_at: 2.hours.ago)
      ssa_attempt2 = create_original(
        filing_type: "w2_gu_w3_ss",
        agency: "ssa",
        sequence_number: 2,
        supersedes_filing_record: ssa_attempt1,
        status: "accepted",
        resolved_at: 1.hour.ago,
        confirmation_number: "SSA-2"
      )
      create_amendment(filing_type: "w2_gu_w3_ss", agency: "ssa", supersedes: ssa_attempt2, status: "submitted", confirmation_number: "SSA-AMEND-1")

      # DRT: Attempt #1 rejected/superseded + Attempt #2 rejected (no active replacement -> fallback to latest sequence_number)
      drt_attempt1 = create_original(filing_type: "w2_gu_w3_ss", agency: "drt", status: "rejected", resolved_at: 3.hours.ago, confirmation_number: "DRT-1")
      drt_attempt1.update!(superseded_at: 2.hours.ago)
      create_original(
        filing_type: "w2_gu_w3_ss",
        agency: "drt",
        sequence_number: 2,
        supersedes_filing_record: drt_attempt1,
        status: "rejected",
        resolved_at: 1.hour.ago,
        confirmation_number: "DRT-2"
      )

      # 1099-NEC: standalone external-original amendment with no original row -> still not_filed
      create_amendment(filing_type: "form_1099_nec", agency: "drt", status: "submitted", confirmation_number: "1099-EXT-AMEND")

      progress = YearEnd::FilingProgress.new(company: company, year: 2026).call.index_by { |row| [ row[:filing_type], row[:agency] ] }

      expect(progress[[ "w2_gu_w3_ss", "ssa" ]]).to include(status: "accepted", confirmation_number: "SSA-2")
      expect(progress[[ "w2_gu_w3_ss", "drt" ]]).to include(status: "rejected", confirmation_number: "DRT-2")
      expect(progress[[ "form_1099_nec", "drt" ]]).to include(status: "not_filed", confirmation_number: nil)
    end
  end

  describe "2. YearEnd::ClientsOverview" do
    before do
      create(:payroll_filing_responsibility, :annual, company: company, tax_year: 2026, filing_type: "w2_gu", responsible_party: "cornerstone", source_cutoff_date: nil)
      create(:payroll_filing_responsibility, :annual, company: company, tax_year: 2026, filing_type: "form_1099", responsible_party: "no_filing", source_cutoff_date: nil)
    end

    it "applies the same original-preferred-then-latest-fallback contract across batched company queries" do
      attempt1 = create_original(filing_type: "w2_gu_w3_ss", agency: "ssa", status: "rejected", resolved_at: 3.hours.ago, confirmation_number: "OV-SSA-1")
      attempt1.update!(superseded_at: 2.hours.ago)
      attempt2 = create_original(
        filing_type: "w2_gu_w3_ss",
        agency: "ssa",
        sequence_number: 2,
        supersedes_filing_record: attempt1,
        status: "accepted",
        resolved_at: 1.hour.ago,
        confirmation_number: "OV-SSA-2"
      )
      create_amendment(filing_type: "w2_gu_w3_ss", agency: "ssa", supersedes: attempt2, status: "submitted", confirmation_number: "OV-SSA-AMEND")

      overview = YearEnd::ClientsOverview.new(user: actor, year: 2026, enqueue_missing_checks: false).call
      client_row = overview[:clients].find { |row| row[:company_id] == company.id }
      ssa_progress = client_row[:filing_progress].find { |row| row[:filing_type] == "w2_gu_w3_ss" && row[:agency] == "ssa" }

      expect(ssa_progress).to include(status: "accepted", confirmation_number: "OV-SSA-2")
    end
  end

  describe "3. PayrollFilingRecordsController original lookups", type: :request do
    let(:source) do
      PayrollFilingSourceSnapshot::Result.new(
        snapshot: { schema_version: "v1", company_id: company.id },
        fingerprint: "a" * 64
      )
    end

    before do
      allow_any_instance_of(Api::V1::Admin::PayrollFilingRecordsController).to receive(:current_company_id).and_return(company.id)
      allow_any_instance_of(Api::V1::Admin::PayrollFilingRecordsController).to receive(:current_company).and_return(company)
      allow_any_instance_of(Api::V1::Admin::PayrollFilingRecordsController).to receive(:current_user).and_return(actor)
      allow(PayrollFilingSourceSnapshot).to receive(:new).and_return(instance_double(PayrollFilingSourceSnapshot, call: source))
    end

    it "returns the preferred original and original-only chain while ignoring amendment rows" do
      attempt1 = create_original(filing_type: "w1", quarter: 3, status: "rejected", resolved_at: 3.hours.ago, confirmation_number: "CTRL-W1-1")
      attempt1.update!(superseded_at: 2.hours.ago)
      attempt2 = create_original(
        filing_type: "w1",
        quarter: 3,
        sequence_number: 2,
        supersedes_filing_record: attempt1,
        status: "accepted",
        resolved_at: 1.hour.ago,
        confirmation_number: "CTRL-W1-2"
      )
      create_amendment(filing_type: "w1", quarter: 3, supersedes: attempt2, status: "submitted", confirmation_number: "CTRL-W1-AMEND")

      get "/api/v1/admin/payroll_filing_records", params: { filing_type: "w1", tax_year: 2026, quarter: 3 }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("filing", "id")).to eq(attempt2.id)
      expect(response.parsed_body.fetch("filings").map { |row| row["id"] }).to eq([ attempt1.id, attempt2.id ])
    end
  end

  describe "4. PayrollRevisionPaymentPreflight" do
    let(:pay_period) do
      create(:pay_period, :committed, company: company, start_date: Date.new(2026, 7, 1), end_date: Date.new(2026, 7, 15), pay_date: Date.new(2026, 7, 20))
    end

    it "blocks payroll rollback broadly when any filing record exists (rejected original or standalone amendment)" do
      expect(PayrollRevisionPaymentPreflight.new(pay_period: pay_period).call[:eligible]).to be(true)

      rejected = create_original(filing_type: "w1", quarter: 3, status: "rejected", resolved_at: 1.hour.ago)
      result = PayrollRevisionPaymentPreflight.new(pay_period: pay_period).call
      expect(result[:eligible]).to be(false)
      expect(result[:blockers].join(" ")).to match(/tax filing evidence/)

      # Different company with only a standalone amendment also blocks rollback
      company2 = create(:company)
      period2 = create(:pay_period, :committed, company: company2, start_date: Date.new(2026, 7, 1), end_date: Date.new(2026, 7, 15), pay_date: Date.new(2026, 7, 20))
      PayrollFilingRecord.create!(
        company: company2,
        filing_type: "w1",
        tax_year: 2026,
        quarter: 3,
        filing_kind: "amendment",
        sequence_number: 1,
        lineage_preserved: true,
        external_original_reference: { provider_label: "Prior Provider", confirmation_number: "EXT-Q3", original_filed_on: "2026-07-15" },
        status: "rejected",
        submitted_at: 2.hours.ago,
        resolved_at: 1.hour.ago,
        confirmation_number: "EXT-AMEND-REJ",
        source_fingerprint: "c" * 64
      )
      expect(rejected.status).to eq("rejected")
      expect(PayrollRevisionPaymentPreflight.new(pay_period: period2).call[:eligible]).to be(false)
    end
  end

  describe "5. EmployeeVerificationItems::Recorder" do
    let(:department) { create(:department, company: company) }
    let(:employee) { create(:employee, company: company, department: department) }

    before do
      period = create(:pay_period, :committed, company: company, start_date: Date.new(2026, 7, 1), end_date: Date.new(2026, 7, 15), pay_date: Date.new(2026, 7, 20))
      create(:payroll_item, company: company, employee: employee, pay_period: period, gross_pay: 1_500, net_pay: 1_200)
    end

    it "keeps the non-rejected contract across multi-attempt originals and amendments" do
      attempt1 = create_original(filing_type: "w1", quarter: 3, status: "rejected", resolved_at: 2.hours.ago)
      expect(EmployeeVerificationItems::Recorder.tax_filing_impact_for(employee)["filed_quarters"]).to eq([])

      attempt1.update!(superseded_at: 1.hour.ago)
      create_original(filing_type: "w1", quarter: 3, sequence_number: 2, supersedes_filing_record: attempt1, status: "accepted", resolved_at: 30.minutes.ago)
      expect(EmployeeVerificationItems::Recorder.tax_filing_impact_for(employee)["filed_quarters"]).to eq([ "2026-Q3" ])

      # Non-rejected annual amendment also surfaces 2026-Annual
      create_amendment(filing_type: "w2_gu_w3_ss", agency: "ssa", status: "submitted")
      expect(EmployeeVerificationItems::Recorder.tax_filing_impact_for(employee)["filed_quarters"]).to eq([ "2026-Annual", "2026-Q3" ])
    end
  end

  describe "6. EmployeeTippedOccupationsController", type: :request do
    let(:department) { create(:department, company: company) }
    let(:employee) { create(:employee, company: company, department: department) }
    let!(:occupation) do
      employee.employee_tipped_occupations.create!(
        occupation_code: CompanyJobRole::CODES.keys.first,
        effective_from: Date.new(2026, 1, 1)
      )
    end

    before do
      allow_any_instance_of(Api::V1::Admin::EmployeeTippedOccupationsController).to receive(:current_company_id).and_return(company.id)
      allow_any_instance_of(Api::V1::Admin::EmployeeTippedOccupationsController).to receive(:current_company).and_return(company)
      allow_any_instance_of(Api::V1::Admin::EmployeeTippedOccupationsController).to receive(:current_user).and_return(actor)
      allow_any_instance_of(Api::V1::Admin::EmployeeTippedOccupationsController).to receive(:revalidate_current_company_write_access!)
    end

    it "blocks deleting tipped occupation codes when any W-2 filing row exists (rejected original or amendment)" do
      create_original(filing_type: "w2_gu_w3_ss", agency: "ssa", tax_year: 2026, status: "rejected", resolved_at: 1.hour.ago)

      delete "/api/v1/admin/employees/#{employee.id}/tipped_occupations/#{occupation.id}"
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to match(/overlaps a W-2 filing for 2026/)
      expect(EmployeeTippedOccupation.exists?(occupation.id)).to be(true)

      # Standalone W-2 amendment for a separate year also blocks deletion
      occ_2025 = employee.employee_tipped_occupations.create!(
        occupation_code: CompanyJobRole::CODES.keys.second,
        effective_from: Date.new(2025, 1, 1),
        effective_to: Date.new(2025, 12, 31)
      )
      create_amendment(filing_type: "w2_gu_w3_ss", agency: "legacy", tax_year: 2025, status: "submitted")
      delete "/api/v1/admin/employees/#{employee.id}/tipped_occupations/#{occ_2025.id}"
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to match(/overlaps a W-2 filing for 2025/)
    end
  end

  describe "7. PriorProviderHistory::Reversal" do
    it "blocks reversal for post-activation amendment or replacement events in the target tax year without blocking a different tax year" do
      hist_company, hist_actor, _employees, _runs, payload = history_fixture(period_count: 2)
      onboarding = convert_history(hist_company, hist_actor, payload)
      activate_history(onboarding, hist_actor)
      onboarding.reload

      doc = create(:client_document, company: hist_company, uploaded_by: hist_actor, category: "filing_evidence", visible_to_client: false)
      # Amendment event in a DIFFERENT tax year (2025) must NOT block 2026 reversal
      other_year_amendment = PayrollFilingRecord.create!(
        company: hist_company,
        filing_type: "w1",
        tax_year: 2025,
        quarter: 4,
        filing_kind: "amendment",
        sequence_number: 1,
        lineage_preserved: true,
        external_original_reference: { provider_label: "Prior Provider", confirmation_number: "EXT-2025", original_filed_on: "2025-10-15" },
        status: "submitted",
        submitted_at: onboarding.activated_at + 1.minute,
        confirmation_number: "AMEND-2025",
        source_fingerprint: "c" * 64
      )
      PayrollFilingEvent.create!(
        payroll_filing_record: other_year_amendment,
        company: hist_company,
        recorded_by: hist_actor,
        evidence_document: doc,
        event_type: "submitted",
        to_status: "submitted",
        occurred_at: onboarding.activated_at + 1.minute,
        reference_number: "AMEND-2025",
        preparer_name: hist_actor.name,
        source_fingerprint: "c" * 64,
        idempotency_key: SecureRandom.uuid
      )

      # Same tax year (2026) post-activation amendment event MUST block 2026 reversal
      same_year_amendment = PayrollFilingRecord.create!(
        company: hist_company,
        filing_type: "w1",
        tax_year: 2026,
        quarter: 1,
        filing_kind: "amendment",
        sequence_number: 1,
        lineage_preserved: true,
        external_original_reference: { provider_label: "Prior Provider", confirmation_number: "EXT-2026", original_filed_on: "2026-04-15" },
        status: "submitted",
        submitted_at: onboarding.activated_at + 2.minutes,
        confirmation_number: "AMEND-2026",
        source_fingerprint: "d" * 64
      )
      PayrollFilingEvent.create!(
        payroll_filing_record: same_year_amendment,
        company: hist_company,
        recorded_by: hist_actor,
        evidence_document: doc,
        event_type: "submitted",
        to_status: "submitted",
        occurred_at: onboarding.activated_at + 2.minutes,
        reference_number: "AMEND-2026",
        preparer_name: hist_actor.name,
        source_fingerprint: "d" * 64,
        idempotency_key: SecureRandom.uuid
      )

      expect { reverse_history(onboarding, hist_actor) }
        .to raise_error(ArgumentError, /Filing evidence exists after activation/)

      # Verify a second onboarding with only a different-year amendment CAN reverse
      hist_company2, hist_actor2, _employees2, _runs2, payload2 = history_fixture(period_count: 2)
      onboarding2 = convert_history(hist_company2, hist_actor2, payload2)
      activate_history(onboarding2, hist_actor2)
      onboarding2.reload
      doc2 = create(:client_document, company: hist_company2, uploaded_by: hist_actor2, category: "filing_evidence", visible_to_client: false)
      other_year_only = PayrollFilingRecord.create!(
        company: hist_company2,
        filing_type: "w1",
        tax_year: 2025,
        quarter: 4,
        filing_kind: "amendment",
        sequence_number: 1,
        lineage_preserved: true,
        external_original_reference: { provider_label: "Prior Provider", confirmation_number: "EXT-2025-2", original_filed_on: "2025-10-15" },
        status: "submitted",
        submitted_at: onboarding2.activated_at + 1.minute,
        confirmation_number: "AMEND-2025-2",
        source_fingerprint: "e" * 64
      )
      PayrollFilingEvent.create!(
        payroll_filing_record: other_year_only,
        company: hist_company2,
        recorded_by: hist_actor2,
        evidence_document: doc2,
        event_type: "submitted",
        to_status: "submitted",
        occurred_at: onboarding2.activated_at + 1.minute,
        reference_number: "AMEND-2025-2",
        preparer_name: hist_actor2.name,
        source_fingerprint: "e" * 64,
        idempotency_key: SecureRandom.uuid
      )

      expect(reverse_history(onboarding2, hist_actor2).status).to eq("reversed")
    end
  end
end
