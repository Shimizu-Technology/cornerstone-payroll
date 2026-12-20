# frozen_string_literal: true

require "rails_helper"

RSpec.describe EmployeeW4SummaryBuilder do
  include W4ReviewSpecHelpers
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

  it "defaults as_of_pay_date to the next open pay period pay date and falls back to Guam today" do
    travel_to(Time.utc(2026, 6, 15, 2)) do
      fallback = described_class.new(employee: employee).call
      expect(fallback[:as_of_pay_date]).to eq("2026-06-15")
      expect(fallback[:default_pay_date]).to eq("2026-06-15")
      expect(fallback[:default_pay_date_source]).to eq("today")
      expect(fallback[:default_pay_date_label]).to eq("Today")

      create(
        :pay_period,
        :committed,
        company: company,
        start_date: Date.new(2026, 6, 1),
        end_date: Date.new(2026, 6, 14),
        pay_date: Date.new(2026, 6, 19)
      )
      next_open = create(
        :pay_period,
        company: company,
        status: "draft",
        start_date: Date.new(2026, 6, 15),
        end_date: Date.new(2026, 6, 28),
        pay_date: Date.new(2026, 7, 3)
      )
      create(
        :pay_period,
        company: company,
        status: "draft",
        start_date: Date.new(2026, 6, 29),
        end_date: Date.new(2026, 7, 12),
        pay_date: Date.new(2026, 7, 17)
      )

      open_default = described_class.new(employee: employee).call
      expect(open_default[:as_of_pay_date]).to eq(next_open.pay_date.iso8601)
      expect(open_default[:default_pay_date]).to eq("2026-07-03")
      expect(open_default[:default_pay_date_source]).to eq("next_open_pay_period")
      expect(open_default[:default_pay_date_label]).to eq("Next open pay period")
    end
  end

  it "shows the election payroll actually used for a past pay date and warns when a backdated election was entered later" do
    election_a = nil
    election_b = nil

    travel_to(Time.utc(2026, 6, 15, 2)) do
      election_a = employee.employee_w4_elections.create!(
        company: company,
        effective_on: Date.new(2026, 1, 15),
        filing_status: "single",
        w4_form_version: 2026,
        w4_signed_on: Date.new(2026, 1, 10),
        w4_source_reference: "Initial 2026 paper W-4",
        source: "staff",
        reason: "2026 W-4 on file",
        created_by: staff_user
      )
      period = create(
        :pay_period,
        :committed,
        company: company,
        start_date: Date.new(2026, 6, 1),
        end_date: Date.new(2026, 6, 12),
        pay_date: Date.new(2026, 6, 15)
      )
      create(
        :payroll_item,
        pay_period: period,
        company: company,
        employee: employee,
        employment_type: "hourly",
        pay_rate: 25,
        hours_worked: 80,
        gross_pay: 2000,
        fit_taxable_wages: 2000,
        withholding_tax: 150,
        tax_rule_snapshot: {
          "w4" => {
            "election_id" => election_a.id,
            "election_source" => election_a.source,
            "filing_status_entered" => "single"
          }
        }
      )
    end

    travel_to(Time.utc(2026, 7, 1, 2)) do
      election_b = employee.employee_w4_elections.create!(
        company: company,
        effective_on: Date.new(2026, 6, 1),
        filing_status: "married",
        w4_form_version: 2026,
        w4_signed_on: Date.new(2026, 6, 1),
        w4_source_reference: "Backdated 2026 W-4",
        source: "staff",
        reason: "Entered late after payroll committed",
        created_by: staff_user
      )

      expect(employee.w4_election_on(Date.new(2026, 6, 15))).to eq(election_b)

      summary = described_class.new(employee: employee, as_of_pay_date: Date.new(2026, 6, 15)).call
      expect(summary.dig(:effective_election, :id)).to eq(election_a.id)
      expect(summary.dig(:effective_election, :status_for_pay_date)).to eq("used_by_payroll")
      expect(summary.dig(:effective_election, :used_by_payroll)).to be(true)

      expect(summary[:payroll_usage]).to include(
        has_payroll_item: true,
        used_election_id: election_a.id,
        current_history_election_id: election_b.id,
        differs_from_current_history: true,
        summary_label: "Payroll used election ##{election_a.id} for this pay date"
      )
      expect(summary.dig(:payroll_usage, :warning)).to include("Payroll used election ##{election_a.id}")
      expect(summary.dig(:payroll_usage, :warning)).to include("election ##{election_b.id}")
      expect(summary.dig(:payroll_usage, :warning)).to include("entered later")
      expect(summary[:completeness_hints].pluck(:code)).to include("payroll_used_different_election")

      by_id = summary[:elections].index_by { |row| row[:id] }
      expect(by_id.fetch(election_a.id)[:status_for_pay_date]).to eq("used_by_payroll")
      expect(by_id.fetch(election_b.id)[:status_for_pay_date]).to eq("entered_after_payroll")
    end
  end

  it "attributes who entered and who approved elections for staff and uses owner labels for clients" do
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
      w4_source_reference: "Client internal binder ref",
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

    staff_summary = described_class.new(employee: employee, as_of_pay_date: Date.new(2026, 5, 1), audience: :staff).call
    staff_by_id = staff_summary[:elections].index_by { |row| row[:id] }

    expect(staff_by_id.fetch(approved_election.id)).to include(
      entered_by_name: "Pat Manager",
      approved_by_name: "Dana Staff",
      approval_status: "approved"
    )
    expect(staff_by_id.fetch(direct_election.id)).to include(
      entered_by_name: "Pat Manager",
      approved_by_name: "Dana Staff",
      approval_status: "verified"
    )

    client_summary = described_class.new(employee: employee, as_of_pay_date: Date.new(2026, 5, 1), audience: :client, viewer: client_manager).call
    client_by_id = client_summary[:elections].index_by { |row| row[:id] }

    expect(client_summary.to_json).not_to include("Dana Staff", "Client internal binder ref")
    expect(client_by_id.fetch(approved_election.id)).to include(
      entered_by_name: "You",
      approved_by_name: "Cornerstone",
      signed_by_label: "Employee (on paper)",
      approval_status: "approved"
    )
    expect(client_by_id.fetch(direct_election.id)).to include(
      entered_by_name: "You",
      approved_by_name: "Cornerstone",
      signed_by_label: "Employee (on paper)",
      approval_status: "verified"
    )
    expect(client_by_id.fetch(direct_election.id).keys).not_to include(:reason, :w4_source_reference, :created_by_id)
  end

  it "flags 2026 exempt elections for Feb 16, 2027 paper renewal, marks overdue after Feb 16, and clears when renewed" do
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

    due_summary = described_class.new(employee: employee, as_of_pay_date: Date.new(2027, 2, 16)).call
    expect(due_summary[:exempt_renewal]).to include(
      flagged: true,
      election_id: exempt_2026.id,
      exempt_year: 2026,
      renewal_year: 2027,
      renewal_due_on: "2027-02-16",
      status: "renewal_required",
      paper_only: true
    )
    expect(due_summary[:completeness_hints].pluck(:code)).to include("exempt_renewal_required")

    overdue_summary = described_class.new(employee: employee, as_of_pay_date: Date.new(2027, 2, 17)).call
    expect(overdue_summary[:exempt_renewal]).to include(
      flagged: true,
      status: "overdue",
      renewal_due_on: "2027-02-16"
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

  it "detects exemption wording, linked change-request/verification/document notes, avoids false alarms, and flags possible exempt paychecks" do
    # False alarms should not flag exempt
    false_alarm_election = employee.employee_w4_elections.create!(
      company: company,
      effective_on: Date.new(2026, 1, 10),
      filing_status: "single",
      w4_form_version: 2026,
      w4_signed_on: Date.new(2026, 1, 10),
      w4_source_reference: "FLSA exempt manager; Exempt: no",
      source: "staff",
      reason: "Salaried employee not claiming exempt from tax withholding",
      created_by: staff_user
    )

    clean_summary = described_class.new(employee: employee, as_of_pay_date: Date.new(2026, 6, 1)).call
    expect(clean_summary[:exempt_renewal]).to include(flagged: false, status: "none")
    expect(clean_summary.dig(:effective_election, :exempt_claim, :claimed)).to be(false)

    # "exemption" wording in change-request notes triggers exempt claim
    request = EmployeeChangeRequest.create!(
      company: company,
      employee: employee,
      requested_by: client_manager,
      reviewed_by: staff_user,
      reviewed_at: Time.utc(2026, 2, 1, 3),
      request_kind: "update",
      status: "approved",
      request_notes: "Employee claimed withholding exemption for 2026",
      proposed_changes: { "filing_status" => "single" },
      original_values: { "filing_status" => "single" }
    )
    exemption_election = employee.employee_w4_elections.create!(
      company: company,
      effective_on: Date.new(2026, 2, 1),
      filing_status: "single",
      w4_form_version: 2026,
      w4_signed_on: Date.new(2026, 2, 1),
      source: "client_approved",
      reason: "Approved client employee change request ##{request.id}",
      created_by: staff_user
    )

    exemption_summary = described_class.new(employee: employee, as_of_pay_date: Date.new(2026, 6, 1)).call
    expect(exemption_summary[:exempt_renewal]).to include(flagged: true, election_id: exemption_election.id, status: "renewal_required")

    # Verification note and onboarding doc title also detect exempt
    employee2 = create(:employee, company: company, hire_date: Date.new(2026, 1, 1))
    verified_election = employee2.employee_w4_elections.create!(
      company: company,
      effective_on: Date.new(2026, 1, 15),
      filing_status: "single",
      w4_form_version: 2026,
      w4_signed_on: Date.new(2026, 1, 10),
      source: "client_direct",
      reason: "Initial W-4",
      created_by: client_manager
    )
    EmployeeVerificationItem.create!(
      company: company,
      employee: employee2,
      event_kind: "w4_change",
      status: "verified",
      source_actor: client_manager,
      verified_by: staff_user,
      verified_at: Time.utc(2026, 1, 16, 1),
      verification_note: "Confirmed 2026 withholding exemption on signed paper form",
      source_record: verified_election,
      effective_on: verified_election.effective_on,
      changed_fields: %w[filing_status]
    )
    verified_summary = described_class.new(employee: employee2, as_of_pay_date: Date.new(2026, 6, 1)).call
    expect(verified_summary[:exempt_renewal]).to include(flagged: true, election_id: verified_election.id)

    employee3 = create(:employee, company: company, hire_date: Date.new(2026, 1, 1))
    doc_election = employee3.employee_w4_elections.create!(
      company: company,
      effective_on: Date.new(2026, 1, 15),
      filing_status: "single",
      w4_form_version: 2026,
      w4_signed_on: Date.new(2026, 1, 10),
      source: "staff",
      reason: "Initial W-4",
      created_by: staff_user
    )
    ClientDocument.create!(
      company: company,
      employee: employee3,
      uploaded_by: client_manager,
      title: "2026 Form W-4 Exemption",
      category: "employee_onboarding",
      file_name: "w4-2026.pdf",
      file_key: "synthetic/w4-2026-exemption.pdf",
      content_type: "application/pdf",
      file_size: 1024,
      visible_to_client: true
    )
    doc_summary = described_class.new(employee: employee3, as_of_pay_date: Date.new(2026, 6, 1)).call
    expect(doc_summary[:exempt_renewal]).to include(flagged: true, election_id: doc_election.id)

    # Wording-independent signal: 2026 W-2 paycheck with taxable wages and $0 federal withholding
    employee4 = create(:employee, company: company, hire_date: Date.new(2026, 1, 1))
    employee4.employee_w4_elections.create!(
      company: company,
      effective_on: Date.new(2026, 1, 15),
      filing_status: "single",
      w4_form_version: 2026,
      w4_signed_on: Date.new(2026, 1, 10),
      source: "staff",
      reason: "Standard W-4 entry",
      created_by: staff_user
    )
    period = create(
      :pay_period,
      :committed,
      company: company,
      start_date: Date.new(2026, 5, 1),
      end_date: Date.new(2026, 5, 14),
      pay_date: Date.new(2026, 5, 19)
    )
    create(
      :payroll_item,
      pay_period: period,
      company: company,
      employee: employee4,
      employment_type: "hourly",
      pay_rate: 25,
      hours_worked: 80,
      gross_pay: 2000,
      fit_taxable_wages: 2000,
      withholding_tax: 0,
      additional_withholding: 0
    )
    signal_summary = described_class.new(employee: employee4, as_of_pay_date: Date.new(2026, 6, 1)).call
    expect(signal_summary[:exempt_renewal]).to include(
      flagged: true,
      possible_exempt: true,
      status: "possible_exempt",
      exempt_year: 2026,
      renewal_year: 2027,
      renewal_due_on: "2027-02-16"
    )
    expect(signal_summary.dig(:exempt_renewal, :notice)).to include("Possible exempt, confirm")
    expect(signal_summary[:completeness_hints].pluck(:code)).to include("possible_exempt_confirm")

    # Zero withholding_tax_override also triggers possible_exempt
    employee5 = create(:employee, company: company, hire_date: Date.new(2026, 1, 1))
    create(
      :payroll_item,
      pay_period: period,
      company: company,
      employee: employee5,
      employment_type: "hourly",
      pay_rate: 25,
      hours_worked: 80,
      gross_pay: 2000,
      fit_taxable_wages: 2000,
      withholding_tax: 0,
      withholding_tax_override: 0
    )
    override_summary = described_class.new(employee: employee5, as_of_pay_date: Date.new(2026, 6, 1)).call
    expect(override_summary[:exempt_renewal]).to include(flagged: true, possible_exempt: true, status: "possible_exempt")
    expect(override_summary.dig(:exempt_renewal, :notice)).to include("$0.00 federal withholding override")
    expect(false_alarm_election.id).to be_present
  end

  describe "zero withholding on federal taxable wages" do
    def add_zero_fit_paycheck(pay_date)
      period = create(:pay_period, :calculated, company: company,
        start_date: pay_date - 17, end_date: pay_date - 4, pay_date: pay_date)
      create(:payroll_item, company: company, pay_period: period, employee: employee, employment_type: "hourly",
        gross_pay: 2_000, fit_taxable_wages: 2_000, withholding_tax: 0, additional_withholding: 0)
    end

    def add_exempt_paper_election(year:, effective_on:)
      signed_on = effective_on - 1
      employee.employee_w4_elections.create!(
        company: company, effective_on: effective_on, filing_status: "single", w4_form_version: year,
        w4_signed_on: signed_on, received_on: signed_on, receipt_method: "paper", withholding_exempt: true,
        exempt_tax_year: year, w4_source_reference: "Client office: HR folder",
        source: "paper", reason: "Synthetic exempt W-4", created_by: staff_user
      )
    end

    def summary_at(pay_date)
      described_class.new(employee: employee, as_of_pay_date: pay_date).call
    end

    it "keeps the 2026 summary identical after registering the 2027 edition" do
      pay_date = Date.new(2026, 12, 23)
      registered = W4FormEdition::EDITIONS
      travel_to(Time.utc(2026, 12, 23, 2)) do
        add_zero_fit_paycheck(pay_date)
        stub_const("W4FormEdition::EDITIONS", registered.except(2027).freeze)
        before_registration = summary_at(pay_date)
        expect(before_registration[:exempt_renewal]).to include(possible_exempt: true, exempt_year: 2026)

        stub_const("W4FormEdition::EDITIONS", registered)
        expect(summary_at(pay_date).to_json).to eq(before_registration.to_json)
      end
    end

    it "flags a 2027 paycheck without an exemption only when the 2027 edition is registered" do
      registered = W4FormEdition::EDITIONS
      stub_const("W4FormEdition::EDITIONS", registered.except(2027).freeze)
      pay_date = Date.new(2027, 2, 19)
      add_zero_fit_paycheck(pay_date)
      expect(summary_at(pay_date)[:exempt_renewal]).to include(possible_exempt: false, status: "none")
      add_zero_fit_paycheck(Date.new(2026, 12, 23)).update!(withholding_tax_override: 0)

      stub_const("W4FormEdition::EDITIONS", registered)
      renewal = summary_at(pay_date).fetch(:exempt_renewal)
      expect(renewal).to include(possible_exempt: true, status: "possible_exempt",
        exempt_year: 2027, renewal_year: 2028, renewal_due_on: "2028-02-15")
      expect(renewal[:notice]).to include("2027 W-2 paycheck has federal taxable wages")
    end

    it "keeps a recorded 2025 claim ahead of the 2026 paycheck signal" do
      election = add_exempt_paper_election(year: 2025, effective_on: Date.new(2025, 7, 1))
      pay_date = Date.new(2026, 12, 23)
      add_zero_fit_paycheck(pay_date)

      expect(summary_at(pay_date)[:exempt_renewal]).to include(possible_exempt: false, status: "overdue",
        election_id: election.id, exempt_year: 2025)
    end

    it "does not flag a 2027 paycheck covered by a valid 2027 exemption" do
      election = add_exempt_paper_election(year: 2027, effective_on: Date.new(2027, 1, 1))
      pay_date = Date.new(2027, 2, 19)
      add_zero_fit_paycheck(pay_date)

      expect(summary_at(pay_date)[:exempt_renewal]).to include(possible_exempt: false, status: "renewal_required",
        election_id: election.id, exempt_year: 2027)
    end

    it "flags zero 2027 withholding after the prior exemption lapses" do
      prior = add_exempt_paper_election(year: 2026, effective_on: Date.new(2026, 2, 1))
      deadline = Date.new(2027, 2, 16)
      add_zero_fit_paycheck(deadline)
      expect(summary_at(deadline)[:exempt_renewal]).to include(possible_exempt: false, status: "renewal_required")

      expect(W4ExemptLapseService.run_for_company!(company.id, as_of: deadline.next_day).lapsed_employee_ids).to eq([ employee.id ])
      post_lapse_pay_date = Date.new(2027, 3, 5)
      add_zero_fit_paycheck(post_lapse_pay_date)

      summary = summary_at(post_lapse_pay_date)
      expect(summary[:exempt_renewal]).to include(possible_exempt: true, status: "possible_exempt", exempt_year: 2027)
      expect(summary[:effective_election]).to include(source: "system_exempt_lapse")
      expect(summary[:elections].find { |row| row[:id] == prior.id }.dig(:exempt_claim, :renewal_status)).to eq("lapsed")
    end

    it "keeps an overdue 2026 claim ahead of a 2027 zero-withholding paycheck until the claim lapses" do
      prior = add_exempt_paper_election(year: 2026, effective_on: Date.new(2026, 2, 1))
      pay_date = Date.new(2027, 2, 19)
      add_zero_fit_paycheck(pay_date)

      renewal = summary_at(pay_date).fetch(:exempt_renewal)
      expect(renewal).to include(possible_exempt: false, status: "overdue", election_id: prior.id,
        exempt_year: 2026, renewal_due_on: "2027-02-16")
    end

    it "keeps a 2026 claim awaiting renewal ahead of a future-dated 2027 zero override" do
      prior = add_exempt_paper_election(year: 2026, effective_on: Date.new(2026, 2, 1))
      as_of = Date.new(2027, 1, 8)
      add_zero_fit_paycheck(as_of)
      add_zero_fit_paycheck(Date.new(2027, 2, 26)).update!(withholding_tax_override: 0)

      renewal = summary_at(as_of).fetch(:exempt_renewal)
      expect(renewal).to include(possible_exempt: false, status: "renewal_required", election_id: prior.id,
        exempt_year: 2026)
    end

    def add_paper_election(year:, effective_on:, signed_on:)
      employee.employee_w4_elections.create!(
        company: company, effective_on: effective_on, filing_status: "single", w4_form_version: year,
        w4_signed_on: signed_on, received_on: signed_on, receipt_method: "paper", withholding_exempt: false,
        w4_source_reference: "Client office: HR folder", source: "paper", reason: "Synthetic W-4", created_by: staff_user
      )
    end

    it "keeps the 2027 signal until a later non-exempt election is in force on the as-of date" do
      travel_to(Time.utc(2027, 3, 5, 2)) do
        pay_date = Date.new(2027, 3, 5)
        add_zero_fit_paycheck(pay_date)
        add_paper_election(year: 2027, effective_on: Date.new(2027, 4, 1), signed_on: Date.new(2027, 3, 1))

        expect(summary_at(pay_date)[:exempt_renewal]).to include(possible_exempt: true, exempt_year: 2027)
        expect(summary_at(Date.new(2027, 4, 2))[:exempt_renewal]).to include(possible_exempt: false, status: "none")
      end
    end

    it "keeps the 2026 rule: an election effective after the paycheck clears the signal before it starts" do
      travel_to(Time.utc(2026, 6, 1, 2)) do
        pay_date = Date.new(2026, 6, 1)
        add_zero_fit_paycheck(pay_date)
        expect(summary_at(pay_date)[:exempt_renewal]).to include(possible_exempt: true, exempt_year: 2026)

        add_paper_election(year: 2026, effective_on: Date.new(2026, 7, 1), signed_on: Date.new(2026, 5, 28))
        expect(summary_at(pay_date)[:exempt_renewal]).to include(possible_exempt: false, status: "none")
      end
    end

    it "ignores a 2027 zero override dated after the as-of pay date" do
      as_of = Date.new(2027, 1, 8)
      add_zero_fit_paycheck(Date.new(2027, 2, 26)).update!(withholding_tax_override: 0)

      expect(summary_at(as_of)[:exempt_renewal]).to include(possible_exempt: false, status: "none")
      expect(summary_at(Date.new(2027, 2, 26))[:exempt_renewal]).to include(possible_exempt: true, exempt_year: 2027)
    end
  end

  it "treats a December 15, 2026 signing on the 2027 form as a 2027 renewal and marks edition_after_signed_year as info" do
    exempt_2026 = employee.employee_w4_elections.create!(
      company: company,
      effective_on: Date.new(2026, 1, 15),
      filing_status: "single",
      w4_form_version: 2026,
      w4_signed_on: Date.new(2026, 1, 10),
      w4_source_reference: "2026 paper W-4 EXEMPT",
      source: "staff",
      reason: "2026 exempt claim",
      created_by: staff_user
    )
    dec_renewal = employee.employee_w4_elections.create!(
      company: company,
      effective_on: Date.new(2026, 12, 15),
      filing_status: "single",
      w4_form_version: 2027,
      w4_signed_on: Date.new(2026, 12, 15),
      w4_source_reference: "2027 paper W-4 signed Dec 2026 (EXEMPT)",
      source: "staff",
      reason: "2027 exempt renewal signed early",
      created_by: staff_user
    )

    summary = described_class.new(employee: employee, as_of_pay_date: Date.new(2027, 2, 20)).call
    by_id = summary[:elections].index_by { |row| row[:id] }

    expect(by_id.fetch(exempt_2026.id).dig(:exempt_claim, :renewal_status)).to eq("renewed")
    expect(by_id.fetch(dec_renewal.id).dig(:exempt_claim)).to include(
      claimed: true,
      exempt_year: 2027,
      renewal_year: 2028,
      renewal_due_on: "2028-02-15",
      renewal_status: "renewal_required"
    )

    edition_hint = by_id.fetch(dec_renewal.id)[:completeness_hints].find { |hint| hint[:code] == "edition_after_signed_year" }
    expect(edition_hint).to include(severity: "info")
  end

  it "clears an old exempt renewal flag when a later non-default non-exempt election is entered in the same year" do
    exempt_2026 = employee.employee_w4_elections.create!(
      company: company,
      effective_on: Date.new(2026, 1, 15),
      filing_status: "single",
      w4_form_version: 2026,
      w4_signed_on: Date.new(2026, 1, 10),
      w4_source_reference: "2026 paper W-4 EXEMPT",
      source: "staff",
      reason: "2026 exempt claim",
      created_by: staff_user
    )
    employee.employee_w4_elections.create!(
      company: company,
      effective_on: Date.new(2026, 7, 1),
      filing_status: "married",
      w4_form_version: 2026,
      w4_signed_on: Date.new(2026, 6, 25),
      w4_source_reference: "2026 standard paper W-4",
      source: "staff",
      reason: "Updated to regular withholding",
      created_by: staff_user
    )

    summary = described_class.new(employee: employee, as_of_pay_date: Date.new(2027, 2, 1)).call
    expect(summary[:exempt_renewal]).to include(flagged: false, status: "none")
    prior = summary[:elections].find { |row| row[:id] == exempt_2026.id }
    expect(prior.dig(:exempt_claim, :renewal_status)).to eq("superseded")
  end

  it "applies Step 3 $500 checks for 2020–2025 and uses the registered 2026 and 2027 child amounts" do
    employee.employee_w4_elections.create!(
      company: company,
      effective_on: Date.new(2025, 1, 15),
      filing_status: "single",
      w4_form_version: 2025,
      w4_signed_on: Date.new(2025, 1, 10),
      w4_dependent_credit: 2200,
      source: "staff",
      reason: "2025 W-4 with non-500 increment",
      created_by: staff_user
    )
    employee.employee_w4_elections.create!(
      company: company,
      effective_on: Date.new(2026, 1, 15),
      filing_status: "single",
      w4_form_version: 2026,
      w4_signed_on: Date.new(2026, 1, 10),
      w4_dependent_credit: 2200,
      source: "staff",
      reason: "2026 W-4 with 1 qualifying child",
      created_by: staff_user
    )
    employee.employee_w4_elections.create!(
      company: company,
      effective_on: Date.new(2026, 6, 1),
      filing_status: "single",
      w4_form_version: 2026,
      w4_signed_on: Date.new(2026, 5, 25),
      w4_dependent_credit: 1200,
      source: "staff",
      reason: "2026 W-4 with non-standard Step 3 credit",
      created_by: staff_user
    )

    summary_2025 = described_class.new(employee: employee, as_of_pay_date: Date.new(2025, 6, 1)).call
    hint_2025 = summary_2025[:completeness_hints].find { |hint| hint[:code] == "step3_non_standard_increment" }
    expect(hint_2025).to be_present
    expect(hint_2025[:message]).to include("multiple of $500")

    summary_2026_valid = described_class.new(employee: employee, as_of_pay_date: Date.new(2026, 3, 1)).call
    expect(summary_2026_valid[:completeness_hints].pluck(:code)).not_to include("step3_non_standard_increment")

    summary_2026_custom = described_class.new(employee: employee, as_of_pay_date: Date.new(2026, 7, 1)).call
    hint_2026 = summary_2026_custom[:completeness_hints].find { |hint| hint[:code] == "step3_non_standard_increment" }
    expect(hint_2026).to be_present
    expect(hint_2026[:message]).to include("$2,200 per qualifying child")

    [ [ Date.new(2027, 1, 15), 2_800 ], [ Date.new(2027, 2, 15), 2_200 ] ].each do |effective_on, credit|
      employee.employee_w4_elections.create!(
        company: company, effective_on: effective_on, filing_status: "single", w4_form_version: 2027,
        w4_signed_on: effective_on - 5.days, w4_dependent_credit: credit,
        source: "staff", reason: "Synthetic 2027 Form W-4", created_by: staff_user
      )
    end
    summary_2027_valid = described_class.new(employee: employee, as_of_pay_date: Date.new(2027, 1, 15)).call
    expect(summary_2027_valid[:completeness_hints].pluck(:code)).not_to include("step3_non_standard_increment")
    summary_2027_custom = described_class.new(employee: employee, as_of_pay_date: Date.new(2027, 2, 15)).call
    hint_2027 = summary_2027_custom[:completeness_hints].find { |hint| hint[:code] == "step3_non_standard_increment" }
    expect(hint_2027[:message]).to include("$2,300 per qualifying child")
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
    edition_hint = summary[:completeness_hints].find { |hint| hint[:code] == "edition_after_signed_year" }
    expect(edition_hint[:severity]).to eq("warning")
  end

  it "masks SSNs including letter-adjacent digits and en-dashes, filters W-4 files, and hides staff-only and archived documents from clients" do
    employee.employee_w4_elections.create!(
      company: company,
      effective_on: Date.new(2026, 1, 15),
      filing_status: "single",
      w4_form_version: 2026,
      w4_signed_on: Date.new(2026, 1, 10),
      w4_source_reference: "Scan SSN900–12–3456 and EIN12–3456789",
      source: "staff",
      reason: "Verified ID900123456X on paper form",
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
    non_w4_doc = ClientDocument.create!(
      company: company,
      employee: employee,
      uploaded_by: client_manager,
      title: "Form I-9 Verification",
      category: "employee_onboarding",
      file_name: "i9-2026.pdf",
      file_key: "synthetic/i9-2026.pdf",
      content_type: "application/pdf",
      file_size: 1024,
      visible_to_client: true
    )
    archived_client_doc = ClientDocument.create!(
      company: company,
      employee: employee,
      uploaded_by: client_manager,
      title: "Old 2025 W-4",
      category: "employee_onboarding",
      file_name: "w4-2025.pdf",
      file_key: "synthetic/w4-2025.pdf",
      content_type: "application/pdf",
      file_size: 1024,
      visible_to_client: true,
      archived_at: Time.current,
      archived_by: staff_user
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
      client_document: archived_client_doc,
      reviewed_by: staff_user,
      reviewed_at: Time.current,
      review_note: "Staff verified"
    )

    staff_summary = described_class.new(employee: employee, as_of_pay_date: Date.new(2026, 6, 1), audience: :staff).call
    client_summary = described_class.new(employee: employee, as_of_pay_date: Date.new(2026, 6, 1), audience: :client, viewer: client_manager).call

    expect(staff_summary[:employee]).to include(ssn_last_four: "3456", ssn_masked: "***-**-3456")
    expect(staff_summary.to_json).not_to include("900–12–3456", "900123456", "12–3456789")
    expect(staff_summary.dig(:effective_election, :w4_source_reference)).to eq("Scan SSN***-**-3456 and EIN**-***6789")
    expect(staff_summary.dig(:effective_election, :reason)).to eq("Verified ID***-**-3456X on paper form")

    expect(staff_summary[:linked_documents].pluck(:id)).to contain_exactly(shared_doc.id, staff_only_doc.id, archived_client_doc.id)
    expect(staff_summary[:linked_documents].pluck(:id)).not_to include(non_w4_doc.id)
    expect(staff_summary.dig(:withholding_requirement, :reviewed_by_name)).to eq("Dana Staff")

    expect(client_summary[:linked_documents].pluck(:id)).to eq([ shared_doc.id ])
    expect(client_summary[:linked_documents].first[:uploaded_by_name]).to eq("You")
    expect(client_summary.dig(:withholding_requirement, :reviewed_by_name)).to eq("Cornerstone")
    expect(client_summary.dig(:withholding_requirement, :client_document_id)).to be_nil
    expect(client_summary.dig(:effective_election).keys).not_to include(:w4_source_reference, :reason)
    expect(client_summary.to_json).not_to include("Dana Staff")
  end

  it "falls back to W-4 history with a note for pre-Sep-8 snapshots lacking election_id while honoring explicit nil" do
    election = employee.employee_w4_elections.create!(
      company: company,
      effective_on: Date.new(2026, 1, 15),
      filing_status: "married",
      w4_form_version: 2026,
      w4_signed_on: Date.new(2026, 1, 10),
      source: "staff",
      reason: "2026 W-4 on file",
      created_by: staff_user
    )

    pre_sep_period = create(
      :pay_period,
      :committed,
      company: company,
      start_date: Date.new(2026, 8, 1),
      end_date: Date.new(2026, 8, 14),
      pay_date: Date.new(2026, 8, 19)
    )
    create(
      :payroll_item,
      pay_period: pre_sep_period,
      company: company,
      employee: employee,
      employment_type: "hourly",
      pay_rate: 25,
      hours_worked: 80,
      gross_pay: 2000,
      fit_taxable_wages: 2000,
      withholding_tax: 150,
      tax_rule_snapshot: {
        "w4" => {
          "form_version" => 2026,
          "filing_status_entered" => "married"
        }
      }
    )

    legacy_summary = described_class.new(employee: employee, as_of_pay_date: Date.new(2026, 8, 19)).call
    expect(legacy_summary.dig(:effective_election, :id)).to eq(election.id)
    expect(legacy_summary.dig(:effective_election, :status_for_pay_date)).to eq("active")
    expect(legacy_summary.dig(:effective_election, :used_by_payroll)).to be(false)
    expect(legacy_summary[:payroll_usage]).to include(
      has_payroll_item: true,
      election_id_recorded: false,
      used_election_id: nil,
      differs_from_current_history: false,
      summary_label: nil
    )
    expect(legacy_summary.dig(:payroll_usage, :note)).to include(
      "This paycheck was calculated before Payroll recorded which W-4 it used; showing the W-4 on record for that date"
    )
    expect(legacy_summary[:elections].pluck(:status_for_pay_date)).not_to include("entered_after_payroll")
    expect(legacy_summary[:completeness_hints].pluck(:code)).to include("payroll_snapshot_missing_election_id")
    expect(legacy_summary[:completeness_hints].pluck(:code)).not_to include("payroll_used_default_withholding")

    explicit_nil_period = create(
      :pay_period,
      :committed,
      company: company,
      start_date: Date.new(2026, 9, 1),
      end_date: Date.new(2026, 9, 14),
      pay_date: Date.new(2026, 9, 18)
    )
    create(
      :payroll_item,
      pay_period: explicit_nil_period,
      company: company,
      employee: employee,
      employment_type: "hourly",
      pay_rate: 25,
      hours_worked: 80,
      gross_pay: 2000,
      fit_taxable_wages: 2000,
      withholding_tax: 150,
      tax_rule_snapshot: {
        "w4" => {
          "election_id" => nil,
          "election_source" => nil,
          "filing_status_entered" => "single"
        }
      }
    )

    nil_summary = described_class.new(employee: employee, as_of_pay_date: Date.new(2026, 9, 18)).call
    expect(nil_summary[:effective_election]).to be_nil
    expect(nil_summary[:payroll_usage]).to include(
      has_payroll_item: true,
      election_id_recorded: true,
      used_election_id: nil,
      differs_from_current_history: true,
      summary_label: "Payroll used default withholding for this pay date"
    )
    expect(nil_summary[:elections].find { |row| row[:id] == election.id }[:status_for_pay_date]).to eq("entered_after_payroll")
  end

  it "labels calculated and approved items as Calculated, not committed rather than Payroll used" do
    election = employee.employee_w4_elections.create!(
      company: company,
      effective_on: Date.new(2026, 1, 15),
      filing_status: "single",
      w4_form_version: 2026,
      w4_signed_on: Date.new(2026, 1, 10),
      source: "staff",
      reason: "2026 W-4",
      created_by: staff_user
    )

    calculated_period = create(
      :pay_period,
      company: company,
      status: "calculated",
      start_date: Date.new(2026, 6, 1),
      end_date: Date.new(2026, 6, 14),
      pay_date: Date.new(2026, 6, 19)
    )
    create(
      :payroll_item,
      pay_period: calculated_period,
      company: company,
      employee: employee,
      employment_type: "hourly",
      pay_rate: 25,
      hours_worked: 80,
      gross_pay: 2000,
      fit_taxable_wages: 2000,
      withholding_tax: 150,
      tax_rule_snapshot: { "w4" => { "election_id" => election.id, "election_source" => "staff" } }
    )

    calc_summary = described_class.new(employee: employee, as_of_pay_date: Date.new(2026, 6, 19)).call
    expect(calc_summary[:payroll_usage]).to include(
      has_payroll_item: true,
      pay_period_status: "calculated",
      used_election_id: election.id
    )
    expect(calc_summary.dig(:payroll_usage, :summary_label)).to include("Calculated, not committed")
    expect(calc_summary.dig(:payroll_usage, :summary_label)).not_to include("Payroll used")
    expect(calc_summary.dig(:effective_election, :status_for_pay_date)).to eq("calculated_not_committed")
    expect(calc_summary.dig(:effective_election, :used_by_payroll)).to be(false)

    approved_period = create(
      :pay_period,
      company: company,
      status: "approved",
      start_date: Date.new(2026, 6, 15),
      end_date: Date.new(2026, 6, 28),
      pay_date: Date.new(2026, 7, 3)
    )
    create(
      :payroll_item,
      pay_period: approved_period,
      company: company,
      employee: employee,
      employment_type: "hourly",
      pay_rate: 25,
      hours_worked: 80,
      gross_pay: 2000,
      fit_taxable_wages: 2000,
      withholding_tax: 150,
      tax_rule_snapshot: { "w4" => { "election_id" => election.id, "election_source" => "staff" } }
    )

    approved_summary = described_class.new(employee: employee, as_of_pay_date: Date.new(2026, 7, 3)).call
    expect(approved_summary.dig(:payroll_usage, :pay_period_status)).to eq("approved")
    expect(approved_summary.dig(:payroll_usage, :summary_label)).to include("Calculated, not committed")
    expect(approved_summary.dig(:payroll_usage, :summary_label)).not_to include("Payroll used")
    expect(approved_summary.dig(:effective_election, :status_for_pay_date)).to eq("calculated_not_committed")
  end

  it "ignores voided items, voided pay periods, parallel runs on live companies, and training baselines" do
    election = employee.employee_w4_elections.create!(
      company: company,
      effective_on: Date.new(2026, 1, 15),
      filing_status: "married",
      w4_form_version: 2026,
      w4_signed_on: Date.new(2026, 1, 10),
      source: "staff",
      reason: "Active W-4",
      created_by: staff_user
    )

    # Voided-only pay date (voided payroll item + voided pay period)
    period_with_voided_item = create(
      :pay_period,
      :committed,
      company: company,
      start_date: Date.new(2026, 4, 1),
      end_date: Date.new(2026, 4, 14),
      pay_date: Date.new(2026, 4, 17)
    )
    create(
      :payroll_item,
      pay_period: period_with_voided_item,
      company: company,
      employee: employee,
      employment_type: "hourly",
      pay_rate: 25,
      hours_worked: 80,
      gross_pay: 2000,
      fit_taxable_wages: 2000,
      withholding_tax: 0,
      voided: true,
      tax_rule_snapshot: { "w4" => { "election_id" => nil } }
    )
    voided_period = create(
      :pay_period,
      :committed,
      company: company,
      correction_status: "voided",
      start_date: Date.new(2026, 4, 1),
      end_date: Date.new(2026, 4, 14),
      pay_date: Date.new(2026, 4, 17)
    )
    create(
      :payroll_item,
      pay_period: voided_period,
      company: company,
      employee: employee,
      employment_type: "hourly",
      pay_rate: 25,
      hours_worked: 80,
      gross_pay: 2000,
      fit_taxable_wages: 2000,
      withholding_tax: 0,
      tax_rule_snapshot: { "w4" => { "election_id" => nil } }
    )

    voided_summary = described_class.new(employee: employee, as_of_pay_date: Date.new(2026, 4, 17)).call
    expect(voided_summary.dig(:payroll_usage, :has_payroll_item)).to be(false)
    expect(voided_summary.dig(:effective_election, :id)).to eq(election.id)
    expect(voided_summary.dig(:effective_election, :status_for_pay_date)).to eq("active")
    expect(voided_summary.dig(:exempt_renewal, :flagged)).to be(false)

    # Parallel-run-only pay date and training baseline on a live company
    parallel_period = create(
      :pay_period,
      company: company,
      status: "calculated",
      parallel_run: true,
      start_date: Date.new(2026, 5, 1),
      end_date: Date.new(2026, 5, 14),
      pay_date: Date.new(2026, 5, 19)
    )
    create(
      :payroll_item,
      pay_period: parallel_period,
      company: company,
      employee: employee,
      employment_type: "hourly",
      pay_rate: 25,
      hours_worked: 80,
      gross_pay: 2000,
      fit_taxable_wages: 2000,
      withholding_tax: 0,
      withholding_tax_override: 0,
      tax_rule_snapshot: { "w4" => { "election_id" => nil } }
    )

    parallel_summary = described_class.new(employee: employee, as_of_pay_date: Date.new(2026, 5, 19)).call
    expect(parallel_summary.dig(:payroll_usage, :has_payroll_item)).to be(false)
    expect(parallel_summary.dig(:effective_election, :id)).to eq(election.id)
    expect(parallel_summary.dig(:exempt_renewal, :flagged)).to be(false)

    # Practice copy: includes parallel_run periods, still excludes training baselines
    practice = create(
      :company,
      organization: organization,
      payroll_environment: "migration_rehearsal",
      test_workspace_purpose: "sandbox",
      migration_source_company: company,
      migration_rehearsal_status: "ready"
    )
    practice_emp = create(:employee, company: practice, hire_date: Date.new(2026, 1, 1))
    practice_election = practice_emp.employee_w4_elections.create!(
      company: practice,
      effective_on: Date.new(2026, 1, 10),
      filing_status: "single",
      w4_form_version: 2026,
      w4_signed_on: Date.new(2026, 1, 10),
      source: "staff",
      reason: "Practice W-4",
      created_by: staff_user
    )
    baseline_period = create(
      :pay_period,
      company: practice,
      status: "calculated",
      parallel_run: true,
      start_date: Date.new(2026, 5, 1),
      end_date: Date.new(2026, 5, 14),
      pay_date: Date.new(2026, 5, 19)
    )
    create(
      :payroll_item,
      pay_period: baseline_period,
      company: practice,
      employee: practice_emp,
      employment_type: "hourly",
      pay_rate: 25,
      hours_worked: 80,
      gross_pay: 2000,
      fit_taxable_wages: 2000,
      withholding_tax: 0,
      tax_rule_snapshot: { "w4" => { "election_id" => nil } }
    )
    baseline_period.update_columns(
      status: "approved",
      test_workspace_role: "baseline",
      test_workspace_source_pay_period_id: period_with_voided_item.id
    )

    baseline_only = described_class.new(employee: practice_emp, as_of_pay_date: Date.new(2026, 5, 19)).call
    expect(baseline_only.dig(:payroll_usage, :has_payroll_item)).to be(false)
    expect(baseline_only.dig(:exempt_renewal, :flagged)).to be(false)

    practice_period = create(
      :pay_period,
      company: practice,
      status: "calculated",
      parallel_run: true,
      test_workspace_role: "practice",
      test_workspace_source_pay_period: parallel_period,
      start_date: Date.new(2026, 5, 15),
      end_date: Date.new(2026, 5, 28),
      pay_date: Date.new(2026, 6, 2)
    )
    create(
      :payroll_item,
      pay_period: practice_period,
      company: practice,
      employee: practice_emp,
      employment_type: "hourly",
      pay_rate: 25,
      hours_worked: 80,
      gross_pay: 2000,
      fit_taxable_wages: 2000,
      withholding_tax: 150,
      tax_rule_snapshot: { "w4" => { "election_id" => practice_election.id } }
    )

    practice_summary = described_class.new(employee: practice_emp, as_of_pay_date: Date.new(2026, 6, 2)).call
    expect(practice_summary.dig(:payroll_usage, :has_payroll_item)).to be(true)
    expect(practice_summary.dig(:payroll_usage, :used_election_id)).to eq(practice_election.id)
  end

  it "notes when several payroll items on the same pay date used different elections and agrees when a snapshot names a missing election" do
    election_a = employee.employee_w4_elections.create!(
      company: company,
      effective_on: Date.new(2026, 1, 15),
      filing_status: "single",
      w4_form_version: 2026,
      w4_signed_on: Date.new(2026, 1, 10),
      source: "staff",
      reason: "Election A",
      created_by: staff_user
    )
    election_b = employee.employee_w4_elections.create!(
      company: company,
      effective_on: Date.new(2026, 6, 1),
      filing_status: "married",
      w4_form_version: 2026,
      w4_signed_on: Date.new(2026, 5, 25),
      source: "staff",
      reason: "Election B",
      created_by: staff_user
    )

    regular_period = create(
      :pay_period,
      :committed,
      company: company,
      cycle: "regular",
      run_purpose: "regular",
      start_date: Date.new(2026, 6, 1),
      end_date: Date.new(2026, 6, 14),
      pay_date: Date.new(2026, 6, 19)
    )
    bonus_period = create(
      :pay_period,
      :committed,
      company: company,
      cycle: "regular",
      run_purpose: "bonus",
      start_date: Date.new(2026, 6, 1),
      end_date: Date.new(2026, 6, 14),
      pay_date: Date.new(2026, 6, 19)
    )
    create(
      :payroll_item,
      pay_period: regular_period,
      company: company,
      employee: employee,
      employment_type: "hourly",
      pay_rate: 25,
      hours_worked: 80,
      gross_pay: 2000,
      fit_taxable_wages: 2000,
      withholding_tax: 150,
      tax_rule_snapshot: { "w4" => { "election_id" => election_b.id, "election_source" => "staff" } }
    )
    bonus_item = create(
      :payroll_item,
      pay_period: bonus_period,
      company: company,
      employee: employee,
      employment_type: "hourly",
      pay_rate: 25,
      hours_worked: 0,
      gross_pay: 500,
      fit_taxable_wages: 500,
      withholding_tax: 50,
      tax_rule_snapshot: { "w4" => { "election_id" => election_a.id, "election_source" => "staff" } }
    )

    multi_summary = described_class.new(employee: employee, as_of_pay_date: Date.new(2026, 6, 19)).call
    expect(multi_summary[:payroll_usage]).to include(
      has_payroll_item: true,
      other_runs_differ: true
    )
    expect(multi_summary.dig(:payroll_usage, :other_runs_note)).to include("Another payroll run on 2026-06-19 used a different W-4 election")
    expect(multi_summary[:completeness_hints].pluck(:code)).to include("multiple_runs_different_elections")

    # When both runs used the same election, no differing-runs note is emitted
    bonus_item.update_column(:tax_rule_snapshot, { "w4" => { "election_id" => election_b.id, "election_source" => "staff" } })
    same_summary = described_class.new(employee: employee, as_of_pay_date: Date.new(2026, 6, 19)).call
    expect(same_summary[:payroll_usage]).to include(other_runs_differ: false, other_runs_note: nil)
    expect(same_summary[:completeness_hints].pluck(:code)).not_to include("multiple_runs_different_elections")

    # Snapshot naming an election ID no longer on record
    missing_period = create(
      :pay_period,
      :committed,
      company: company,
      start_date: Date.new(2026, 7, 1),
      end_date: Date.new(2026, 7, 14),
      pay_date: Date.new(2026, 7, 17)
    )
    create(
      :payroll_item,
      pay_period: missing_period,
      company: company,
      employee: employee,
      employment_type: "hourly",
      pay_rate: 25,
      hours_worked: 80,
      gross_pay: 2000,
      fit_taxable_wages: 2000,
      withholding_tax: 150,
      tax_rule_snapshot: { "w4" => { "election_id" => 999_999, "election_source" => "staff" } }
    )

    missing_summary = described_class.new(employee: employee, as_of_pay_date: Date.new(2026, 7, 17)).call
    expect(missing_summary[:effective_election]).to be_nil
    expect(missing_summary[:payroll_usage]).to include(
      has_payroll_item: true,
      election_id_recorded: true,
      used_election_id: 999_999,
      summary_label: "Payroll used election #999999 (no longer on record)"
    )
    expect(missing_summary[:completeness_hints].pluck(:code)).not_to include("no_election_for_pay_date", "payroll_used_default_withholding")
  end

  it "scopes client exempt flags to client-visible sources only and softens client possible-exempt wording" do
    # Staff-only election notes, staff verification_note, and staff-only doc drive staff view only
    staff_election = employee.employee_w4_elections.create!(
      company: company,
      effective_on: Date.new(2026, 1, 15),
      filing_status: "single",
      w4_form_version: 2026,
      w4_signed_on: Date.new(2026, 1, 10),
      w4_source_reference: "Staff internal binder note: EXEMPT",
      source: "staff",
      reason: "Staff entered exempt status",
      created_by: staff_user
    )
    EmployeeVerificationItem.create!(
      company: company,
      employee: employee,
      event_kind: "w4_change",
      status: "verified",
      source_actor: client_manager,
      verified_by: staff_user,
      verified_at: Time.utc(2026, 1, 16, 1),
      verification_note: "Staff-only verification: exempt confirmed",
      source_record: staff_election,
      effective_on: staff_election.effective_on,
      changed_fields: %w[filing_status]
    )
    ClientDocument.create!(
      company: company,
      employee: employee,
      uploaded_by: staff_user,
      title: "Staff-only 2026 W-4 Exempt Note",
      category: "employee_onboarding",
      file_name: "internal-exempt.pdf",
      file_key: "synthetic/internal-exempt.pdf",
      content_type: "application/pdf",
      file_size: 1024,
      visible_to_client: false
    )

    staff_view = described_class.new(employee: employee, as_of_pay_date: Date.new(2026, 6, 1), audience: :staff).call
    client_view = described_class.new(employee: employee, as_of_pay_date: Date.new(2026, 6, 1), audience: :client, viewer: client_manager).call

    expect(staff_view[:exempt_renewal]).to include(flagged: true, election_id: staff_election.id)
    expect(client_view[:exempt_renewal]).to include(flagged: false, status: "none")
    expect(client_view.dig(:effective_election, :exempt_claim, :claimed)).to be(false)

    # Client-entered election / client-visible doc DOES drive client view
    client_emp = create(:employee, company: company, hire_date: Date.new(2026, 1, 1))
    client_election = client_emp.employee_w4_elections.create!(
      company: company,
      effective_on: Date.new(2026, 2, 1),
      filing_status: "single",
      w4_form_version: 2026,
      w4_signed_on: Date.new(2026, 1, 30),
      source: "client_direct",
      reason: "Entered by client",
      created_by: client_manager
    )
    ClientDocument.create!(
      company: company,
      employee: client_emp,
      uploaded_by: client_manager,
      title: "2026 Signed W-4 Exempt",
      category: "employee_onboarding",
      file_name: "w4-exempt.pdf",
      file_key: "synthetic/w4-exempt-client.pdf",
      content_type: "application/pdf",
      file_size: 1024,
      visible_to_client: true
    )
    client_visible_view = described_class.new(employee: client_emp, as_of_pay_date: Date.new(2026, 6, 1), audience: :client, viewer: client_manager).call
    expect(client_visible_view[:exempt_renewal]).to include(flagged: true, election_id: client_election.id)

    # Possible-exempt paycheck signal with $0 override softens client wording (no "override" phrasing)
    signal_emp = create(:employee, company: company, hire_date: Date.new(2026, 1, 1))
    period = create(
      :pay_period,
      :committed,
      company: company,
      start_date: Date.new(2026, 5, 1),
      end_date: Date.new(2026, 5, 14),
      pay_date: Date.new(2026, 5, 19)
    )
    create(
      :payroll_item,
      pay_period: period,
      company: company,
      employee: signal_emp,
      employment_type: "hourly",
      pay_rate: 25,
      hours_worked: 80,
      gross_pay: 2000,
      fit_taxable_wages: 2000,
      withholding_tax: 0,
      withholding_tax_override: 0
    )

    staff_signal = described_class.new(employee: signal_emp, as_of_pay_date: Date.new(2026, 6, 1), audience: :staff).call
    client_signal = described_class.new(employee: signal_emp, as_of_pay_date: Date.new(2026, 6, 1), audience: :client, viewer: client_manager).call
    expect(staff_signal.dig(:exempt_renewal, :notice)).to include("override")
    expect(client_signal[:exempt_renewal]).to include(flagged: true, possible_exempt: true, status: "possible_exempt")
    expect(client_signal.dig(:exempt_renewal, :notice)).not_to match(/override/i)
    expect(client_signal.dig(:exempt_renewal, :notice)).to include("$0.00 federal income tax withheld")
  end

  it "returns applicable false for 1099 contractors" do
    contractor = create(:employee, :contractor, company: company)
    summary = described_class.new(employee: contractor).call
    expect(summary[:applicable]).to be(false)
    expect(summary[:effective_election]).to be_nil
    expect(summary[:elections]).to eq([])
  end

  it "raises a dedicated InvalidPayDateError (not generic ArgumentError) for invalid pay_date strings" do
    expect(described_class::InvalidPayDateError.ancestors).not_to include(ArgumentError)
    expect { described_class.parse_pay_date("2026-02-30") }.to raise_error(described_class::InvalidPayDateError)
    expect { described_class.parse_pay_date("06/15/2026") }.to raise_error(described_class::InvalidPayDateError)
    expect(described_class.parse_pay_date("")).to be_nil
  end

  it "uses the real exempt flag, W4FormEdition deadlines, and labels for the new W-4 sources" do
    paper_exempt = employee.employee_w4_elections.create!(
      company: company,
      effective_on: Date.new(2026, 2, 1),
      filing_status: "single",
      w4_form_version: 2026,
      w4_signed_on: Date.new(2026, 1, 20),
      received_on: Date.new(2026, 1, 22),
      receipt_method: "paper",
      withholding_exempt: true,
      exempt_tax_year: 2026,
      w4_source_reference: "Client office: Binder 3",
      source: "paper",
      reason: "Annual update",
      created_by: staff_user
    )

    before_lapse = described_class.new(employee: employee, as_of_pay_date: Date.new(2027, 2, 16), audience: :staff).call
    expect(before_lapse[:exempt_renewal]).to include(
      flagged: true,
      election_id: paper_exempt.id,
      exempt_year: 2026,
      renewal_year: 2027,
      renewal_due_on: "2027-02-16",
      status: "renewal_required"
    )
    expect(before_lapse.dig(:effective_election, :withholding_exempt)).to be(true)
    expect(before_lapse.dig(:effective_election, :exempt_claim, :recorded_exempt_flag)).to be(true)
    expect(before_lapse.dig(:effective_election, :source_label)).to eq("Paper W-4")
    expect(before_lapse.dig(:effective_election, :received_on)).to eq("2026-01-22")
    expect(before_lapse[:completeness_hints].pluck(:code)).not_to include("exempt_paper_verification")

    lapse = employee.employee_w4_elections.create!(
      company: company,
      effective_on: Date.new(2027, 2, 17),
      filing_status: "single",
      w4_form_version: 2026,
      receipt_method: "system",
      source: "system_exempt_lapse",
      reason: "Automatic exempt lapse after deadline"
    )
    esigned = employee.employee_w4_elections.create!(
      company: company,
      effective_on: Date.new(2027, 3, 1),
      filing_status: "single",
      w4_form_version: 2026,
      w4_signed_on: Date.new(2027, 2, 25),
      received_on: Date.new(2027, 2, 25),
      receipt_method: "employee_esign",
      nonresident_alien: true,
      employee_w4_signature: e_signed_w4_evidence!(employee, signed_on: "2027-02-25"),
      source: "employee_esigned",
      reason: "Employee e-signed W-4",
      created_by: staff_user
    )
    lock_in = employee.employee_w4_elections.create!(
      company: company,
      effective_on: Date.new(2027, 4, 1),
      filing_status: "single",
      w4_form_version: 2026,
      **agency_letter_evidence!(employee, source: "agency_lock_in", effective_on: Date.new(2027, 4, 1), recorded_by: staff_user),
      source: "agency_lock_in",
      reason: "DRT lock-in letter",
      created_by: staff_user
    )
    release = employee.employee_w4_elections.create!(
      company: company,
      effective_on: Date.new(2027, 5, 1),
      filing_status: "single",
      w4_form_version: 2026,
      **agency_letter_evidence!(employee, source: "agency_release", effective_on: Date.new(2027, 5, 1), recorded_by: staff_user),
      source: "agency_release",
      reason: "DRT release letter",
      created_by: staff_user
    )

    staff_summary = described_class.new(employee: employee, as_of_pay_date: Date.new(2027, 5, 15), audience: :staff).call
    staff_by_id = staff_summary[:elections].index_by { |row| row[:id] }

    expect(staff_by_id.fetch(paper_exempt.id).dig(:exempt_claim, :renewal_status)).to eq("renewed")
    expect(staff_by_id.fetch(lapse.id)).to include(
      source_label: "Automatic exempt lapse",
      approval_status: "system_exempt_lapse",
      approval_status_label: "Automatic lapse (expired exemption)"
    )
    expect(staff_by_id.fetch(lapse.id).dig(:exempt_claim, :claimed)).to be(false)
    expect(staff_by_id.fetch(lapse.id)[:completeness_hints].pluck(:code)).to include("system_exempt_lapse_active")
    expect(staff_by_id.fetch(lapse.id)[:completeness_hints].pluck(:code)).not_to include("missing_signed_date", "missing_source_evidence")

    expect(staff_by_id.fetch(esigned.id)).to include(
      source_label: "Employee e-signed",
      signed_by_label: "Employee (electronic)",
      approval_status: "employee_esigned",
      approval_status_label: "E-signed and applied by Cornerstone",
      nonresident_alien: true
    )
    expect(staff_by_id.fetch(esigned.id)[:completeness_hints].pluck(:code)).to include("nonresident_alien_manual_withholding")

    expect(staff_by_id.fetch(lock_in.id)).to include(
      source_label: "Tax agency lock-in",
      approval_status: "agency_lock_in",
      approval_status_label: "Tax agency lock-in directive"
    )
    expect(staff_by_id.fetch(release.id)).to include(
      source_label: "Tax agency release",
      approval_status: "agency_release",
      approval_status_label: "Tax agency release directive"
    )

    client_summary = described_class.new(employee: employee, as_of_pay_date: Date.new(2027, 5, 15), audience: :client, viewer: client_manager).call
    client_by_id = client_summary[:elections].index_by { |row| row[:id] }
    expect(client_by_id.fetch(paper_exempt.id)[:entered_by_name]).to eq("Cornerstone")
    expect(client_by_id.fetch(lapse.id)[:entered_by_name]).to eq("System")
    expect(client_by_id.fetch(esigned.id)[:entered_by_name]).to eq("Employee (electronic)")
    expect(client_by_id.fetch(lock_in.id)[:entered_by_name]).to eq("Cornerstone")
    expect(client_by_id.fetch(release.id)[:entered_by_name]).to eq("Cornerstone")
  end

  it "keeps an exempt claim in renewal_required on Feb 16 and marks it lapsed once as_of_pay_date reaches Feb 17" do
    exempt = employee.employee_w4_elections.create!(
      company: company,
      effective_on: Date.new(2026, 2, 1),
      filing_status: "single",
      w4_form_version: 2026,
      w4_signed_on: Date.new(2026, 1, 20),
      received_on: Date.new(2026, 1, 22),
      receipt_method: "paper",
      withholding_exempt: true,
      exempt_tax_year: 2026,
      w4_source_reference: "Client office: Binder 3",
      source: "paper",
      reason: "2026 exempt W-4",
      created_by: staff_user
    )
    employee.employee_w4_elections.create!(
      company: company,
      effective_on: Date.new(2027, 2, 17),
      filing_status: "single",
      w4_form_version: 2026,
      receipt_method: "system",
      source: "system_exempt_lapse",
      reason: "Automatic exempt lapse after deadline"
    )

    on_deadline = described_class.new(employee: employee, as_of_pay_date: Date.new(2027, 2, 16), audience: :staff).call
    on_deadline_exempt = on_deadline[:elections].find { |row| row[:id] == exempt.id }
    expect(on_deadline_exempt.dig(:exempt_claim, :renewal_status)).to eq("renewal_required")
    expect(on_deadline.dig(:exempt_renewal, :status)).to eq("renewal_required")

    after_deadline = described_class.new(employee: employee, as_of_pay_date: Date.new(2027, 2, 17), audience: :staff).call
    after_deadline_exempt = after_deadline[:elections].find { |row| row[:id] == exempt.id }
    expect(after_deadline_exempt.dig(:exempt_claim, :renewal_status)).to eq("lapsed")
    expect(after_deadline.dig(:exempt_renewal, :status)).to eq("lapsed")
  end

  it "keeps the Feb 17 lapse visible until a future Mar 1 replacement takes effect" do
    exempt = employee.employee_w4_elections.create!(
      company: company,
      effective_on: Date.new(2026, 2, 1),
      filing_status: "single",
      w4_form_version: 2026,
      w4_signed_on: Date.new(2026, 1, 20),
      received_on: Date.new(2026, 1, 22),
      receipt_method: "paper",
      withholding_exempt: true,
      exempt_tax_year: 2026,
      w4_source_reference: "Client office: Binder 4",
      source: "paper",
      reason: "2026 exempt W-4",
      created_by: staff_user
    )
    employee.employee_w4_elections.create!(
      company: company,
      effective_on: Date.new(2027, 2, 17),
      filing_status: "single",
      w4_form_version: 2026,
      receipt_method: "system",
      source: "system_exempt_lapse",
      reason: "Automatic exempt lapse after deadline"
    )
    employee.employee_w4_elections.create!(
      company: company,
      effective_on: Date.new(2027, 3, 1),
      filing_status: "married",
      w4_form_version: 2026,
      w4_signed_on: Date.new(2027, 2, 20),
      received_on: Date.new(2027, 2, 21),
      receipt_method: "paper",
      w4_source_reference: "Client office: Binder 5",
      source: "paper",
      reason: "Post-lapse 2027 replacement W-4",
      created_by: staff_user
    )

    on_lapse = described_class.new(employee: employee, as_of_pay_date: Date.new(2027, 2, 17), audience: :staff).call
    on_lapse_exempt = on_lapse[:elections].find { |row| row[:id] == exempt.id }
    expect(on_lapse_exempt.dig(:exempt_claim, :renewal_status)).to eq("lapsed")
    expect(on_lapse.dig(:exempt_renewal, :status)).to eq("lapsed")

    on_replacement = described_class.new(employee: employee, as_of_pay_date: Date.new(2027, 3, 1), audience: :staff).call
    on_replacement_exempt = on_replacement[:elections].find { |row| row[:id] == exempt.id }
    expect(on_replacement_exempt.dig(:exempt_claim, :renewal_status)).to eq("renewed")
    expect(on_replacement.dig(:exempt_renewal, :status)).to eq("none")
  end
end
