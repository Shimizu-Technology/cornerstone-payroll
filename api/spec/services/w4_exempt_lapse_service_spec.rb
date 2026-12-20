# frozen_string_literal: true

require "rails_helper"

RSpec.describe W4ExemptLapseService do
  include ActiveSupport::Testing::TimeHelpers
  include W4ReviewSpecHelpers

  let(:organization) { create(:organization) }
  let(:company) { create(:company, organization: organization, name: "Harbor Synthetic Co") }
  let(:admin) { create(:user, organization: organization, company: company, role: "org_admin") }
  let(:employee) { create(:employee, company: company, first_name: "Jordan", last_name: "Synthetic", hire_date: Date.new(2026, 1, 5)) }

  def enable_w4_digital!(target_company)
    ModuleSwitch.turn_on!(target_company, "hr.w4_summary", actor: admin, expected_id: nil)
    ModuleSwitch.turn_on!(
      target_company,
      "hr.w4_digital",
      actor: admin,
      expected_id: nil,
      checks: { "staff_script" => "Walkthrough passed" },
      session_claims: { "sub" => "user_admin", "iat" => Time.current.to_i, "fva" => [ 0, 1 ], "two_factor_enabled" => true }
    )
  end

  def create_exempt_2026!(target_employee = employee)
    target_employee.employee_w4_elections.create!(
      company: target_employee.company,
      effective_on: Date.new(2026, 1, 15),
      filing_status: "single",
      w4_form_version: 2026,
      w4_signed_on: Date.new(2026, 1, 10),
      received_on: Date.new(2026, 1, 10),
      receipt_method: "paper",
      withholding_exempt: true,
      exempt_tax_year: 2026,
      nonresident_alien: false,
      w4_source_reference: "Cornerstone file: Binder A",
      source: "paper",
      reason: "2026 paper exempt W-4",
      created_by: admin
    )
  end

  it "does not lapse on the deadline date (Feb 16, 2027) and lapses the day after (Feb 17, 2027)" do
    enable_w4_digital!(company)
    create_exempt_2026!

    on_deadline = described_class.run_for_company!(company.id, as_of: Date.new(2027, 2, 16))
    expect(on_deadline.lapsed_employee_ids).to be_empty
    expect(employee.employee_w4_elections.where(source: "system_exempt_lapse")).to be_empty

    after_deadline = described_class.run_for_company!(company.id, as_of: Date.new(2027, 2, 17))
    expect(after_deadline.lapsed_employee_ids).to eq([ employee.id ])

    lapse = employee.employee_w4_elections.find_by!(source: "system_exempt_lapse")
    expect(lapse).to have_attributes(
      effective_on: Date.new(2027, 2, 17),
      filing_status: "single",
      allowances: 0,
      additional_withholding: 0,
      w4_dependent_credit: 0,
      w4_step2_multiple_jobs: false,
      w4_step4a_other_income: 0,
      w4_step4b_deductions: 0,
      withholding_exempt: false,
      exempt_tax_year: nil,
      nonresident_alien: false,
      w4_signed_on: nil,
      w4_source_reference: nil,
      receipt_method: "system"
    )
    expect(AuditLog.where(company_id: company.id, action: "employee_w4#exempt_lapsed", record_id: lapse.id)).to exist
  end

  it "is idempotent across repeated runs and enforces one lapse per employee per year in the database" do
    enable_w4_digital!(company)
    create_exempt_2026!

    first = described_class.run_for_company!(company.id, as_of: Date.new(2027, 2, 17))
    second = described_class.run_for_company!(company.id, as_of: Date.new(2027, 2, 18))

    expect(first.lapsed_employee_ids).to eq([ employee.id ])
    expect(second.lapsed_employee_ids).to be_empty
    expect(employee.employee_w4_elections.where(source: "system_exempt_lapse").count).to eq(1)

    expect {
      employee.employee_w4_elections.create!(
        company: company,
        effective_on: Date.new(2027, 2, 20),
        filing_status: "single",
        w4_form_version: 2026,
        source: "system_exempt_lapse",
        receipt_method: "system",
        reason: "Duplicate lapse attempt"
      )
    }.to raise_error(ActiveRecord::RecordNotUnique)
  end

  it "still lapses when a non-exempt replacement takes effect after the deadline, preserving the later replacement" do
    enable_w4_digital!(company)
    create_exempt_2026!
    later_replacement = employee.employee_w4_elections.create!(
      company: company,
      effective_on: Date.new(2027, 3, 1),
      filing_status: "married",
      w4_form_version: 2026,
      w4_signed_on: Date.new(2027, 2, 10),
      received_on: Date.new(2027, 2, 10),
      receipt_method: "paper",
      withholding_exempt: false,
      w4_source_reference: "Client office: HR folder",
      source: "paper",
      reason: "Replacement effective March 1",
      created_by: admin
    )

    result = described_class.run_for_company!(company.id, as_of: Date.new(2027, 2, 17))
    expect(result.lapsed_employee_ids).to eq([ employee.id ])

    lapse = employee.employee_w4_elections.find_by!(source: "system_exempt_lapse")
    expect(employee.w4_election_on(Date.new(2027, 2, 16))).to have_attributes(withholding_exempt: true)
    expect(employee.w4_election_on(Date.new(2027, 2, 17))).to eq(lapse)
    expect(employee.w4_election_on(Date.new(2027, 2, 28))).to eq(lapse)
    expect(employee.w4_election_on(Date.new(2027, 3, 1))).to eq(later_replacement)
  end

  it "does not lapse when a renewal takes effect on or before deadline + 1" do
    enable_w4_digital!(company)
    create_exempt_2026!
    employee.employee_w4_elections.create!(
      company: company,
      effective_on: Date.new(2027, 2, 17),
      filing_status: "single",
      w4_form_version: 2027,
      w4_signed_on: Date.new(2027, 2, 10),
      received_on: Date.new(2027, 2, 10),
      receipt_method: "paper",
      withholding_exempt: true,
      exempt_tax_year: 2027,
      w4_source_reference: "Client office: HR folder",
      source: "paper",
      reason: "2027 exempt renewal",
      created_by: admin
    )

    result = described_class.run_for_company!(company.id, as_of: Date.new(2027, 2, 17))
    expect(result.lapsed_employee_ids).to be_empty
    expect(employee.employee_w4_elections.where(source: "system_exempt_lapse")).to be_empty
  end

  describe "the registered final 2027 edition (renew by Feb 15, 2028)" do
    def exempt_election!(year:, effective_on:, received_on:, reason:)
      employee.employee_w4_elections.create!(
        company: company, effective_on: effective_on, filing_status: "single", w4_form_version: year,
        w4_signed_on: received_on, received_on: received_on, receipt_method: "paper", withholding_exempt: true,
        exempt_tax_year: year, nonresident_alien: false, w4_source_reference: "Cornerstone file: Binder B",
        source: "paper", reason: reason, created_by: admin
      )
    end

    before do
      enable_w4_digital!(company)
      exempt_election!(year: 2027, effective_on: Date.new(2027, 1, 8), received_on: Date.new(2027, 1, 4), reason: "2027 paper exempt W-4")
    end

    it "keeps a 2027 exemption through Feb 15, 2028 and lapses it on Feb 16, 2028" do
      expect(W4FormEdition.fetch(2027).exempt_renewal_deadline).to eq(Date.new(2028, 2, 15))
      expect(described_class.expired_editions_on(Date.new(2028, 2, 15)).map(&:year)).not_to include(2027)

      on_deadline = described_class.run_for_company!(company.id, as_of: Date.new(2028, 2, 15))
      expect(on_deadline.lapsed_employee_ids).to be_empty

      after_deadline = described_class.run_for_company!(company.id, as_of: Date.new(2028, 2, 16))
      expect(after_deadline.lapsed_employee_ids).to eq([ employee.id ])
      expect(employee.employee_w4_elections.find_by!(source: "system_exempt_lapse"))
        .to have_attributes(effective_on: Date.new(2028, 2, 16), withholding_exempt: false, exempt_tax_year: nil)
    end

    it "does not lapse a 2027 exemption renewed on the deadline, Feb 15, 2028" do
      travel_to(Time.zone.local(2028, 2, 15, 12)) do
        exempt_election!(year: 2028, effective_on: Date.new(2028, 2, 16), received_on: Date.new(2028, 2, 15), reason: "2028 exempt renewal")
      end

      result = described_class.run_for_company!(company.id, as_of: Date.new(2028, 2, 16))
      expect(result.lapsed_employee_ids).to be_empty
      expect(employee.employee_w4_elections.where(source: "system_exempt_lapse")).to be_empty
    end
  end

  it "skips an employee when the pending exempt renewal hook returns true (W4-3 hook)" do
    enable_w4_digital!(company)
    create_exempt_2026!

    checker = ->(employee:, exempt_year:, deadline:) do
      employee.id == self.employee.id && exempt_year == 2026 && deadline == Date.new(2027, 2, 16)
    end

    result = described_class.run_for_company!(
      company.id,
      as_of: Date.new(2027, 2, 17),
      pending_renewal_checker: checker
    )
    expect(result.lapsed_employee_ids).to be_empty
    expect(result.skipped_pending_employee_ids).to eq([ employee.id ])
    expect(employee.employee_w4_elections.where(source: "system_exempt_lapse")).to be_empty
  end

  it "still lapses an already-recorded exemption after hr.w4_digital is turned off so payroll is not stranded" do
    enable_w4_digital!(company)
    create_exempt_2026!
    switch = CompanyModuleSwitch.open.find_by!(company_id: company.id, key: "hr.w4_digital")
    ModuleSwitch.turn_off!(company, "hr.w4_digital", actor: admin, expected_id: switch.id, reason: "Pause digital W-4 pilot")
    expect(ModuleSwitch.on?(company, "hr.w4_digital")).to be(false)

    result = described_class.run_for_company!(company.id, as_of: Date.new(2027, 2, 17))
    expect(result.lapsed_employee_ids).to eq([ employee.id ])
    lapse = employee.employee_w4_elections.find_by!(source: "system_exempt_lapse")
    expect(lapse.effective_on).to eq(Date.new(2027, 2, 17))

    post_deadline = create(:pay_period, :calculated, company: company,
      start_date: Date.new(2027, 2, 15), end_date: Date.new(2027, 2, 28), pay_date: Date.new(2027, 3, 5))
    create(:payroll_item, company: company, employee: employee, pay_period: post_deadline,
      tax_rule_snapshot: { "w4" => { "election_id" => lapse.id } })
    expect { EmployeeDocumentReadiness.require_payroll_ready!(post_deadline) }.not_to raise_error
  end

  describe LapseExpiredW4ExemptionsJob do
    it "lapses any already-recorded expired exemption regardless of switch state using RLS-safe per-company scoping" do
      other_company = create(:company, organization: organization, name: "Switch Off Synthetic Co")
      other_employee = create(:employee, company: other_company, first_name: "Morgan", last_name: "Synthetic", hire_date: Date.new(2026, 1, 5))
      non_exempt_company = create(:company, organization: organization, name: "Regular Synthetic Co")
      non_exempt_employee = create(:employee, company: non_exempt_company, first_name: "Taylor", last_name: "Regular", hire_date: Date.new(2026, 1, 5))

      enable_w4_digital!(company)
      create_exempt_2026!(employee)
      create_exempt_2026!(other_employee)

      described_class.perform_now("2027-02-17")

      expect(employee.employee_w4_elections.where(source: "system_exempt_lapse").count).to eq(1)
      expect(other_employee.employee_w4_elections.where(source: "system_exempt_lapse").count).to eq(1)
      expect(non_exempt_employee.employee_w4_elections.where(source: "system_exempt_lapse")).to be_empty
    end

    it "is scheduled daily at 00:15 Guam time in Solid Queue recurring.yml" do
      recurring = YAML.safe_load_file(Rails.root.join("config/recurring.yml"))
      entry = recurring.dig("production", "lapse_expired_w4_exemptions")

      expect(entry).to include(
        "class" => "LapseExpiredW4ExemptionsJob",
        "schedule" => "15 0 * * * Pacific/Guam"
      )
    end
  end

  describe "AddW4ExemptLapseUniqueIndex migration" do
    before { require Rails.root.join("db/migrate/20261202130000_add_w4_exempt_lapse_unique_index") }

    it "maintains a valid partial unique index and rebuilds it if a prior run left an INVALID index" do
      valid = ActiveRecord::Base.connection.select_value(<<~SQL)
        SELECT i.indisvalid
        FROM pg_index i
        JOIN pg_class c ON c.oid = i.indexrelid
        JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname = current_schema()
          AND c.relname = 'idx_employee_w4_elections_one_lapse_per_year'
      SQL
      expect(valid).to eq(true)

      migration = AddW4ExemptLapseUniqueIndex.new
      executed_sql = []
      allow(migration).to receive(:select_value).and_return(1)
      allow(migration).to receive(:execute) { |sql| executed_sql << sql }

      migration.up

      expect(executed_sql.first).to include("DROP INDEX CONCURRENTLY IF EXISTS idx_employee_w4_elections_one_lapse_per_year")
      expect(executed_sql.second).to include("CREATE UNIQUE INDEX CONCURRENTLY IF NOT EXISTS idx_employee_w4_elections_one_lapse_per_year")
      expect(executed_sql.second).to include("date_part('year'::text, effective_on)")
    end
  end

  it "holds the lapse for a timely pending renewal, then lapses in the same transaction on invalidation" do
    manager = create(:user, :with_client_assignment, company: company, organization: organization, role: :client)
    travel_to(Time.utc(2027, 2, 18, 1)) do
      enable_w4_digital!(company)
      create_exempt_2026!
      request = W4ReviewSubmission.call!(employee: employee, actor: manager, attributes: paper_w4(
        received_on: "2027-02-15", w4_form_version: 2027, withholding_exempt: true, filing_status: "single"
      ))
      expect(request.w4_timing.due_on).to eq(Date.new(2027, 2, 17))

      result = described_class.run_for_company!(company.id)
      expect(result.skipped_pending_employee_ids).to eq([ employee.id ])
      expect(employee.employee_w4_elections.where(source: "system_exempt_lapse")).to be_empty

      request.reject!(actor: admin, invalid_reason: "other", review_notes: "Synthetic renewal was unsigned")
      lapse = employee.employee_w4_elections.find_by!(source: "system_exempt_lapse")
      expect(lapse.effective_on).to eq(Date.new(2027, 2, 17))
    end
  end

  it "lapses after the last reportable closed payday when invalidating a pending renewal" do
    enable_w4_digital!(company)
    expired = create_exempt_2026!
    manager = create(:user, :with_client_assignment, company: company, organization: organization, role: :client)
    renewal = travel_to(Time.utc(2027, 2, 10, 12)) do
      W4ReviewSubmission.call!(employee: employee, actor: manager, attributes: paper_w4(received_on: "2027-02-10",
        filing_status: "single", w4_form_version: 2027, withholding_exempt: true, exempt_tax_year: 2027))
    end
    closed = Date.new(2027, 2, 19)
    create(:pay_period, company: company, start_date: closed - 14, end_date: closed - 1, pay_date: closed)
      .update_columns(status: "committed")
    create(:pay_period, company: company, start_date: closed + 1, end_date: closed + 14, pay_date: closed + 15)
      .update_columns(status: "approved", parallel_run: true)

    travel_to(Time.utc(2027, 2, 20, 12)) do
      renewal.reject!(actor: admin, invalid_reason: "identity_doubt", review_notes: nil)
    end

    expect(employee.w4_election_on(closed)).to eq(expired)
    expect(employee.w4_election_on(closed.next_day)).to have_attributes(source: "system_exempt_lapse", effective_on: closed.next_day)
  end

  it "lapses even with an undecided timely renewal after the switch is turned off" do
    enable_w4_digital!(company)
    create_exempt_2026!
    manager = create(:user, :with_client_assignment, company: company, organization: organization, role: :client)
    renewal = travel_to(Time.utc(2027, 2, 10, 12)) do
      W4ReviewSubmission.call!(employee: employee, actor: manager, attributes: paper_w4(received_on: "2027-02-10",
        filing_status: "single", w4_form_version: 2027, withholding_exempt: true, exempt_tax_year: 2027))
    end
    activation = CompanyModuleSwitch.open.find_by!(company: company, key: described_class::KEY)
    ModuleSwitch.turn_off!(company, described_class::KEY, actor: admin, expected_id: activation.id, reason: "Synthetic switch-off verification")

    result = described_class.run_for_company!(company.id, as_of: Date.new(2027, 2, 17))
    expect(result.lapsed_employee_ids).to eq([ employee.id ])
    expect(renewal.reload).to be_pending
  end
end
