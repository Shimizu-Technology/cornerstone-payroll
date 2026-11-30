# frozen_string_literal: true

require "rails_helper"

RSpec.describe EmployeeW4SummaryBuilder do
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:company) { create(:company, organization: organization, name: "Harbor Example Co") }
  let(:department) { create(:department, company: company, name: "Operations") }
  let(:staff_user) { create(:user, organization: organization, company: company, role: "manager", name: "Dana Staff") }
  let(:client_manager) do
    create(:user, :with_client_assignment, organization: organization, company: company, role: "client",
      client_access_level: "manager", name: "Pat Manager")
  end
  let(:employee) do
    create(
      :employee,
      company: company,
      department: department,
      first_name: "Alex",
      last_name: "Rivera",
      ssn_encrypted: "900-12-3456",
      hire_date: Date.new(2025, 1, 10)
    )
  end

  it "resolves the election in effect for a given pay date, upcoming election, and signed-after-pay-date status" do
    travel_to(Time.utc(2026, 6, 15, 2)) do
      earlier = employee.employee_w4_elections.create!(
        company: company,
        effective_on: Date.new(2025, 1, 10),
        filing_status: "single",
        w4_form_version: 2025,
        w4_signed_on: Date.new(2025, 1, 10),
        w4_source_reference: "Paper W-4 2025",
        source: "employee_creation",
        reason: "Initial hire W-4",
        created_by: staff_user
      )
      current = employee.employee_w4_elections.create!(
        company: company,
        effective_on: Date.new(2026, 3, 1),
        filing_status: "married",
        w4_form_version: 2026,
        w4_signed_on: Date.new(2026, 2, 20),
        w4_dependent_credit: 2000,
        w4_step2_multiple_jobs: true,
        w4_step4a_other_income: 1200,
        w4_step4b_deductions: 500,
        additional_withholding: 25,
        w4_source_reference: "Signed paper W-4 in binder",
        source: "staff",
        reason: "Marriage status update",
        created_by: staff_user
      )
      upcoming = employee.employee_w4_elections.create!(
        company: company,
        effective_on: Date.new(2026, 9, 1),
        filing_status: "head_of_household",
        w4_form_version: 2026,
        w4_signed_on: Date.new(2026, 6, 10),
        source: "staff",
        reason: "Scheduled change",
        created_by: staff_user
      )

      summary = described_class.new(employee: employee, as_of_pay_date: Date.new(2026, 6, 15)).call

      expect(summary[:applicable]).to be(true)
      expect(summary[:as_of_pay_date]).to eq("2026-06-15")
      expect(summary.dig(:effective_election, :id)).to eq(current.id)
      expect(summary.dig(:upcoming_election, :id)).to eq(upcoming.id)
      expect(summary[:elections].map { |item| [ item[:id], item[:status_for_pay_date] ] }).to eq([
        [ upcoming.id, "upcoming" ],
        [ current.id, "active" ],
        [ earlier.id, "superseded" ]
      ])

      earlier_summary = described_class.new(employee: employee, as_of_pay_date: Date.new(2025, 12, 1)).call
      expect(earlier_summary.dig(:effective_election, :id)).to eq(earlier.id)
      expect(earlier_summary.dig(:upcoming_election, :id)).to eq(current.id)

      before_hire = described_class.new(employee: employee, as_of_pay_date: Date.new(2024, 12, 31)).call
      expect(before_hire[:effective_election]).to be_nil
      expect(before_hire[:completeness_hints].pluck(:code)).to include("no_election_for_pay_date")
    end
  end

  it "attributes who entered and who approved elections across staff, client_approved, and client_direct sources" do
    request = EmployeeChangeRequest.create!(
      company: company,
      employee: employee,
      requested_by: client_manager,
      reviewed_by: staff_user,
      reviewed_at: Time.utc(2026, 2, 1, 3),
      request_kind: "update",
      status: "approved",
      proposed_changes: { "filing_status" => "married" },
      original_values: { "filing_status" => "single" }
    )
    approved_election = employee.employee_w4_elections.create!(
      company: company,
      effective_on: Date.new(2026, 2, 5),
      filing_status: "married",
      w4_form_version: 2026,
      w4_signed_on: Date.new(2026, 2, 1),
      source: "client_approved",
      reason: "Approved client employee change request ##{request.id}",
      created_by: staff_user
    )
    direct_election = employee.employee_w4_elections.create!(
      company: company,
      effective_on: Date.new(2026, 4, 1),
      filing_status: "single",
      w4_form_version: 2026,
      w4_signed_on: Date.new(2026, 3, 25),
      source: "client_direct",
      reason: "Client manager entered updated W-4",
      created_by: client_manager
    )
    EmployeeVerificationItem.create!(
      company: company,
      employee: employee,
      event_kind: "w4_change",
      status: "verified",
      source_actor: client_manager,
      verified_by: staff_user,
      verified_at: Time.utc(2026, 4, 2, 1),
      source_record: direct_election,
      effective_on: direct_election.effective_on,
      changed_fields: %w[filing_status]
    )

    summary = described_class.new(employee: employee, as_of_pay_date: Date.new(2026, 5, 1)).call
    by_id = summary[:elections].index_by { |row| row[:id] }

    expect(by_id.fetch(approved_election.id)).to include(
      entered_by_name: "Pat Manager",
      approved_by_name: "Dana Staff",
      approval_status: "approved"
    )
    expect(by_id.fetch(direct_election.id)).to include(
      entered_by_name: "Pat Manager",
      approved_by_name: "Dana Staff",
      approval_status: "verified"
    )
  end

  it "flags 2026 exempt elections for Feb 15, 2027 paper renewal, marks overdue after Feb 15, and clears when renewed" do
    exempt_2026 = employee.employee_w4_elections.create!(
      company: company,
      effective_on: Date.new(2026, 1, 15),
      filing_status: "single",
      w4_form_version: 2026,
      w4_signed_on: Date.new(2026, 1, 10),
      w4_source_reference: "2026 paper W-4 claiming EXEMPT",
      source: "staff",
      reason: "Employee claimed exempt for 2026",
      created_by: staff_user
    )

    due_summary = described_class.new(employee: employee, as_of_pay_date: Date.new(2027, 2, 15)).call
    expect(due_summary[:exempt_renewal]).to include(
      flagged: true,
      election_id: exempt_2026.id,
      exempt_year: 2026,
      renewal_year: 2027,
      renewal_due_on: "2027-02-15",
      status: "renewal_required",
      paper_only: true
    )
    expect(due_summary[:completeness_hints].pluck(:code)).to include("exempt_renewal_required")

    overdue_summary = described_class.new(employee: employee, as_of_pay_date: Date.new(2027, 2, 16)).call
    expect(overdue_summary[:exempt_renewal]).to include(
      flagged: true,
      status: "overdue",
      renewal_due_on: "2027-02-15"
    )
    expect(overdue_summary[:completeness_hints].pluck(:code)).to include("exempt_renewal_overdue")

    employee.employee_w4_elections.create!(
      company: company,
      effective_on: Date.new(2027, 2, 10),
      filing_status: "single",
      w4_form_version: 2027,
      w4_signed_on: Date.new(2027, 2, 10),
      w4_source_reference: "2027 paper W-4 non-exempt standard",
      source: "staff",
      reason: "Renewed for 2027 (non-exempt)",
      created_by: staff_user
    )

    renewed_summary = described_class.new(employee: employee, as_of_pay_date: Date.new(2027, 3, 1)).call
    expect(renewed_summary[:exempt_renewal]).to include(flagged: false, status: "none")
    prior_exempt = renewed_summary[:elections].find { |row| row[:id] == exempt_2026.id }
    expect(prior_exempt.dig(:exempt_claim, :renewal_status)).to eq("renewed")
  end

  it "emits edition vs signed date, Step 3 rounding, and exempt-with-adjustments completeness hints" do
    employee.employee_w4_elections.create!(
      company: company,
      effective_on: Date.new(2026, 1, 15),
      filing_status: "single",
      w4_form_version: 2027,
      w4_signed_on: Date.new(2026, 1, 10),
      w4_dependent_credit: 2000.50,
      w4_source_reference: "Signed W-4 Exempt",
      source: "staff",
      reason: "Exempt claim with Step 3 entry",
      created_by: staff_user
    )

    summary = described_class.new(employee: employee, as_of_pay_date: Date.new(2026, 6, 1)).call
    codes = summary[:completeness_hints].pluck(:code)
    expect(codes).to include("edition_after_signed_year", "step3_not_whole_dollars", "exempt_with_adjustments")
  end

  it "masks SSNs and redacts tax IDs from free-text fields, and hides staff-only documents from clients" do
    employee.employee_w4_elections.create!(
      company: company,
      effective_on: Date.new(2026, 1, 15),
      filing_status: "single",
      w4_form_version: 2026,
      w4_signed_on: Date.new(2026, 1, 10),
      w4_source_reference: "Scan for 900-12-3456 and EIN 12-3456789",
      source: "staff",
      reason: "Verified 900123456 on paper form",
      created_by: staff_user
    )

    shared_doc = ClientDocument.create!(
      company: company,
      employee: employee,
      uploaded_by: client_manager,
      title: "Signed 2026 W-4",
      category: "employee_onboarding",
      file_name: "w4-2026.pdf",
      file_key: "synthetic/w4-2026.pdf",
      content_type: "application/pdf",
      file_size: 1024,
      visible_to_client: true
    )
    staff_only_doc = ClientDocument.create!(
      company: company,
      employee: employee,
      uploaded_by: staff_user,
      title: "Internal W-4 review scan",
      category: "employee_onboarding",
      file_name: "internal-w4.pdf",
      file_key: "synthetic/internal-w4.pdf",
      content_type: "application/pdf",
      file_size: 1024,
      visible_to_client: false
    )
    EmployeeDocumentRequirement.create!(
      company: company,
      employee: employee,
      requirement_type: "withholding_election",
      label: "Signed withholding election",
      status: "verified",
      client_document: staff_only_doc,
      reviewed_by: staff_user,
      reviewed_at: Time.current,
      review_note: "Staff verified"
    )

    staff_summary = described_class.new(employee: employee, as_of_pay_date: Date.new(2026, 6, 1), audience: :staff).call
    client_summary = described_class.new(employee: employee, as_of_pay_date: Date.new(2026, 6, 1), audience: :client).call

    expect(staff_summary[:employee]).to include(ssn_last_four: "3456", ssn_masked: "***-**-3456")
    expect(staff_summary.to_json).not_to include("900-12-3456", "900123456", "12-3456789")
    expect(staff_summary.dig(:effective_election, :w4_source_reference)).to eq("Scan for ***-**-3456 and EIN **-***6789")
    expect(staff_summary.dig(:effective_election, :reason)).to eq("Verified ***-**-3456 on paper form")

    expect(staff_summary[:linked_documents].pluck(:id)).to contain_exactly(shared_doc.id, staff_only_doc.id)
    expect(staff_summary.dig(:withholding_requirement, :reviewed_by_name)).to eq("Dana Staff")

    expect(client_summary[:linked_documents].pluck(:id)).to eq([ shared_doc.id ])
    expect(client_summary.dig(:withholding_requirement, :reviewed_by_name)).to be_nil
    expect(client_summary.dig(:withholding_requirement, :client_document_id)).to be_nil
  end

  it "returns applicable false for 1099 contractors" do
    contractor = create(:employee, :contractor, company: company)
    summary = described_class.new(employee: contractor).call
    expect(summary[:applicable]).to be(false)
    expect(summary[:effective_election]).to be_nil
    expect(summary[:elections]).to eq([])
  end
end
