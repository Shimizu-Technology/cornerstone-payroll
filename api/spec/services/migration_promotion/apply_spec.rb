# frozen_string_literal: true

require "rails_helper"

RSpec.describe MigrationPromotion::Apply do
  before { ensure_verified_test_tax_years(2024, 2025, 2026) }
  let(:organization) { create(:organization) }
  let(:target_company) { create(:company, organization: organization, name: "MoSa's Hotbox — Clean Migration") }
  let(:actor) { create(:user, company: target_company, organization: organization, role: "admin") }
  let(:source_batch) do
    create(
      :historical_import_batch,
      company: target_company,
      status: "locked",
      importer_version: "legacy-test-importer"
    )
  end
  let(:rehearsal) do
    create(
      :company,
      organization: organization,
      name: "MoSa's Migration Test",
      payroll_environment: "migration_rehearsal",
      test_workspace_purpose: "migration_rehearsal",
      migration_source_company: target_company,
      migration_source_batch: source_batch,
      migration_rehearsal_status: "ready"
    )
  end
  let!(:target_employee) do
    create(
      :employee,
      company: target_company,
      department: create(:department, company: target_company),
      first_name: "Ana",
      last_name: "Existing",
      pay_rate: 15,
      payment_delivery_method: "direct_deposit"
    )
  end
  let!(:source_employee) do
    create(
      :employee,
      company: rehearsal,
      department: create(:department, company: rehearsal),
      test_workspace_source_employee: target_employee,
      first_name: "Ana",
      last_name: "Updated",
      pay_rate: 22,
      payment_delivery_method: "direct_deposit"
    )
  end
  let!(:new_source_employee) do
    create(
      :employee,
      company: rehearsal,
      department: source_employee.department,
      first_name: "New",
      last_name: "Employee",
      pay_rate: 19
    )
  end
  let!(:historical_target_employee) do
    create(:employee, company: target_company, status: "inactive", first_name: "Archived", last_name: "Identity")
  end
  let!(:historical_worker) do
    create(
      :historical_worker,
      historical_import_batch: source_batch,
      company: target_company,
      employee: historical_target_employee,
      external_key: "archived-identity",
      mapping_status: "exact_match"
    )
  end
  let!(:historical_employee_ytd) do
    EmployeeYtdTotal.create!(employee: historical_target_employee, year: 2025, gross_pay: 9_000, net_pay: 7_000)
  end
  let!(:first_source_period) do
    create_source_period(
      start_date: Date.new(2026, 8, 24),
      end_date: Date.new(2026, 9, 6),
      pay_date: Date.new(2026, 9, 10),
      status: "calculated",
      items: [ [ source_employee, 1_200, 960 ] ]
    )
  end
  let!(:second_source_period) do
    create_source_period(
      start_date: Date.new(2026, 9, 7),
      end_date: Date.new(2026, 9, 20),
      pay_date: Date.new(2026, 9, 24),
      status: "approved",
      items: [ [ source_employee, 1_300, 1_020 ], [ new_source_employee, 800, 690 ] ]
    )
  end
  let!(:source_loan_deduction_type) do
    DeductionType.create!(
      company: rehearsal,
      name: "Employee advance",
      category: "post_tax",
      sub_category: "loan",
      active: true
    )
  end
  let!(:source_loan) do
    EmployeeLoan.create!(
      company: rehearsal,
      employee: source_employee,
      deduction_type: source_loan_deduction_type,
      name: "Employee advance",
      original_amount: 500,
      current_balance: 500,
      payment_amount: 100,
      start_date: Date.new(2026, 8, 1),
      first_deduction_date: first_source_period.pay_date,
      status: "active"
    )
  end
  let!(:source_employee_deduction) do
    EmployeeDeduction.create!(
      employee: source_employee,
      deduction_type: source_loan_deduction_type,
      amount: 100,
      active: true
    )
  end
  let!(:source_loan_payroll_deductions) do
    [ first_source_period, second_source_period ].map do |period|
      PayrollItemDeduction.create!(
        payroll_item: period.payroll_items.find_by!(employee: source_employee),
        deduction_type: source_loan_deduction_type,
        employee_loan: source_loan,
        amount: 100,
        category: "post_tax",
        label: source_loan_deduction_type.name,
        loan_schedule_snapshot: {}
      )
    end
  end
  let!(:replaceable_draft) do
    create(
      :pay_period,
      company: target_company,
      start_date: first_source_period.start_date,
      end_date: first_source_period.end_date,
      pay_date: first_source_period.pay_date
    )
  end
  let!(:existing_employee_ytd) do
    EmployeeYtdTotal.create!(employee: target_employee, year: 2026, gross_pay: 100, net_pay: 80)
  end
  let!(:existing_company_ytd) do
    CompanyYtdTotal.create!(company: target_company, year: 2026, gross_pay: 200, net_pay: 160)
  end
  let!(:backup) do
    create(
      :company,
      organization: organization,
      name: "MoSa's Hotbox — Backup",
      payroll_environment: "migration_rehearsal",
      test_workspace_purpose: "backup_snapshot",
      migration_source_company: target_company,
      migration_source_batch: source_batch,
      migration_rehearsal_status: "ready",
      test_workspace_sealed_at: Time.current,
      test_workspace_manifest: {
        "promotion_source_rehearsal_id" => rehearsal.id,
        "source_fingerprint" => MigrationPromotion::TargetFingerprint.call(target_company)
      }
    )
  end

  def create_source_period(start_date:, end_date:, pay_date:, status:, items:)
    period = create(
      :pay_period,
      company: rehearsal,
      start_date: start_date,
      end_date: end_date,
      pay_date: pay_date,
      status: status
    )
    items.each do |employee, gross_pay, net_pay|
      create(
        :payroll_item,
        pay_period: period,
        employee: employee,
        gross_pay: gross_pay,
        net_pay: net_pay,
        withholding_tax: gross_pay - net_pay,
        hours_worked: 80
      )
    end
    period
  end

  subject(:apply) do
    described_class.new(
      rehearsal: rehearsal,
      actor: actor,
      acknowledgement: described_class::ACKNOWLEDGEMENT,
      payment_dispositions: {
        first_source_period.id => "record_only",
        second_source_period.id => "record_only"
      }
    ).call
  end

  it "atomically replaces the empty draft, synchronizes setup, and records both payrolls without payment side effects" do
    source_role = rehearsal.company_job_roles.create!(name: "Server", occupation_code: "102")
    existing_role = target_company.company_job_roles.create!(name: "Server", active: false)
    [ source_employee, new_source_employee ].each { |person| person.update!(company_job_role: source_role, job_title: source_role.name) }
    first_source_period.update_columns(rollback_review_required: true)
    expect { apply }.to change { target_company.pay_periods.committed.count }.from(0).to(2)

    promoted = target_company.pay_periods.committed.period_chronological.to_a
    expect(replaceable_draft.class.exists?(replaceable_draft.id)).to be(false)
    expect(promoted.map(&:promotion_source_pay_period_id)).to eq([ first_source_period.id, second_source_period.id ])
    expect(promoted.map(&:promotion_payment_disposition)).to eq(%w[record_only record_only])
    expect(promoted).to all(have_attributes(run_purpose_source: "production_migration", parallel_run: false, rollback_review_required: false))
    expect(promoted).to all(have_attributes(tax_sync_status: nil, tax_sync_idempotency_key: nil))
    expect(promoted.first.payroll_items.sole.payment_delivery_method).to eq("direct_deposit")
    expect(promoted.flat_map(&:payroll_items)).to all(have_attributes(check_number: nil, check_printed_at: nil))
    expect(promoted.sum { |period| period.payroll_items.sum(:gross_pay) }).to eq(3_300.to_d)
    expect(promoted.sum { |period| period.payroll_items.sum(:net_pay) }).to eq(2_670.to_d)

    target_employee.reload
    expect(existing_role.reload).to have_attributes(active: true, occupation_code: "102")
    expect(target_employee.company_job_role).to eq(existing_role)
    expect(target_company.employees.find_by!(first_name: "New", last_name: "Employee").company_job_role).to eq(existing_role)
    expect(target_employee).to have_attributes(first_name: "Ana", last_name: "Updated", pay_rate: 22.to_d)
    expect(target_company.employees.find_by!(first_name: "New", last_name: "Employee").pay_rate).to eq(19.to_d)
    # M3-4: the rehearsal's compensation history replaces the target's.
    expect(target_employee.employee_compensation_changes.map(&:pay_rate)).to eq([ 22.to_d ])
    expect(target_company.employees.find_by!(first_name: "New", last_name: "Employee").employee_compensation_changes.sole.pay_rate).to eq(19.to_d)
    expect(EmployeeYtdTotal.find_by!(employee: target_employee, year: 2026)).to have_attributes(
      gross_pay: 2_600.to_d,
      net_pay: 2_060.to_d
    )
    expect(CompanyYtdTotal.find_by!(company: target_company, year: 2026)).to have_attributes(
      gross_pay: 3_500.to_d,
      net_pay: 2_830.to_d
    )
    expect(historical_employee_ytd.reload).to have_attributes(gross_pay: 9_000.to_d, net_pay: 7_000.to_d)
    expect(historical_target_employee.reload).to have_attributes(status: "inactive", first_name: "Archived")
    expect(promoted.map { |period| period.payroll_liability_postings.count }).to eq([ 1, 1 ])
    promoted_loan = target_company.employee_loans.find_by!(name: source_loan.name)
    expect(promoted_loan).to have_attributes(current_balance: 300.to_d, status: "active")
    expect(promoted_loan.loan_transactions.payments.count).to eq(2)

    expect(rehearsal.reload.test_workspace_sealed_at).to be_present
    expect(rehearsal.test_workspace_manifest).to include(
      "promotion_status" => "completed",
      "promotion_backup_company_id" => backup.id,
      "promoted_pay_period_ids" => promoted.map(&:id)
    )
    expect(AuditLog.where(action: "migration_promotion#completed", company: target_company)).to exist
  end

  # Issue #1119: the floor-cut record names rehearsal loans. Commit's loan
  # guard must find it under the promoted loan, or promotion is refused.
  it "remaps a floor-cut loan record to the promoted loan" do
    floor_item = second_source_period.payroll_items.find_by!(employee: source_employee)
    floor_item.payroll_item_deductions.where(employee_loan: source_loan).delete_all
    floor_item.update_columns(
      loan_deduction: 50, net_pay: 0,
      custom_columns_data: {
        "requested_loan_deduction" => "50.0",
        PayrollItem::FLOOR_CAPPED_LOANS_KEY => {
          source_loan.id.to_s => { "requested" => "100.0", "reason" => PayrollItem::NET_PAY_FLOOR_REASON }
        }
      }
    )

    expect { apply }.not_to raise_error

    promoted_loan = target_company.employee_loans.find_by!(name: source_loan.name)
    promoted_item = target_company.pay_periods.find_by!(promotion_source_pay_period_id: second_source_period.id)
      .payroll_items.find_by!(employee: target_employee)
    expect(promoted_item.floor_capped_loan_payments.keys).to eq([ promoted_loan.id.to_s ])
    expect(promoted_item.custom_columns_data["requested_loan_deduction"]).to eq("50.0")
    expect(promoted_loan.reload.current_balance).to eq(400.to_d)
    expect(promoted_loan.loan_transactions.payments.count).to eq(1)
  end

  it "keeps unpaid payrolls in the normal live review workflow without applying financial effects" do
    promoted = described_class.new(
      rehearsal: rehearsal,
      actor: actor,
      acknowledgement: described_class::ACKNOWLEDGEMENT,
      payment_dispositions: {
        first_source_period.id => "record_only",
        second_source_period.id => "process_in_cornerstone"
      }
    ).call

    historical, unpaid = promoted
    expect(historical).to have_attributes(status: "committed", promotion_payment_disposition: "record_only")
    expect(unpaid).to have_attributes(
      status: "calculated",
      promotion_payment_disposition: "process_in_cornerstone",
      approved_at: nil,
      committed_at: nil
    )
    expect(historical.payroll_liability_postings.count).to eq(1)
    expect(unpaid.payroll_liability_postings).to be_empty
    expect(EmployeeYtdTotal.find_by!(employee: target_employee, year: 2026)).to have_attributes(
      gross_pay: 1_300.to_d,
      net_pay: 1_040.to_d
    )
    expect(CompanyYtdTotal.find_by!(company: target_company, year: 2026)).to have_attributes(
      gross_pay: 1_400.to_d,
      net_pay: 1_120.to_d
    )
  end

  it "requires one explicit payment disposition for every payroll" do
    expect {
      described_class.new(
        rehearsal: rehearsal,
        actor: actor,
        acknowledgement: described_class::ACKNOWLEDGEMENT,
        payment_dispositions: { first_source_period.id => "record_only" }
      ).call
    }.to raise_error(ArgumentError, /Choose whether each rehearsal payroll/)
  end

  it "appends approved retirement evidence while preserving existing history and copying fresh employees" do
    evidence = { tax_year: 2026, prior_year_wage_status: "verified", prior_year_fica_wages: 160_000,
      prior_year_wage_source: "Employer W-2GU Box 3", employer_additions_before_system: 1_000,
      opening_balances_verified: true, source_reference: "Provider reconciliation", reason: "Initial annual review" }
    old = target_employee.employee_retirement_year_inputs.create!(evidence.merge(company: target_company))
    source_employee.employee_retirement_year_inputs.create!(evidence.merge(company: rehearsal))
    source_employee.employee_retirement_year_inputs.create!(evidence.merge(company: rehearsal,
      employer_additions_before_system: 900, reason: "Approved correction"))
    new_source_employee.employee_retirement_year_inputs.create!(evidence.merge(company: rehearsal,
      external_roth_deferrals: 2_000))
    mapping = MigrationPromotion::EmployeeMapper.new(rehearsal: rehearsal).call

    result = MigrationPromotion::SetupSynchronizer.new(rehearsal: rehearsal, target_company: target_company,
      actor: actor, mapping: mapping).call

    expect(old.reload.employer_additions_before_system).to eq(1_000.to_d)
    expect(target_employee.employee_retirement_year_inputs.count).to eq(2)
    expect(target_employee.retirement_year_input_for(2026)).to have_attributes(
      company: target_company, created_by: actor, employer_additions_before_system: 900.to_d,
      source_reference: "Provider reconciliation", reason: "Approved correction")
    fresh = result.fetch(:employees).fetch(new_source_employee.id)
    expect(fresh.employee_retirement_year_inputs.count).to eq(1)
    expect(fresh.retirement_year_input_for(2026)).to have_attributes(company: target_company,
      created_by: actor, external_roth_deferrals: 2_000.to_d)
  end

  # Cutover sync copies each rehearsal worker's taxpayer IDs onto the live
  # worker under TenantScope.as_system (CompaniesController#apply_migration_promotion).
  # Synthetic IDs only: 000-area SSNs and 00-prefix EINs are never issued.
  describe "contractor taxpayer ID changes during setup sync" do
    include W9SpecHelpers

    let!(:target_contractor) do
      create(:employee, :contractor, company: target_company, department: target_employee.department,
        first_name: "Kai", last_name: "Contractor", ssn_encrypted: "000-31-0001")
    end
    let!(:target_business) do
      create(:employee, :business_contractor, company: target_company, department: target_employee.department,
        business_name: "Synthetic Works LLC", contractor_ein: "00-0003101")
    end
    let!(:source_contractor) do
      create(:employee, :contractor, company: rehearsal, department: source_employee.department,
        test_workspace_source_employee: target_contractor, first_name: "Kai", last_name: "Contractor", ssn_encrypted: "000-31-0002")
    end
    let!(:source_business) do
      create(:employee, :business_contractor, company: rehearsal, department: source_employee.department,
        test_workspace_source_employee: target_business, business_name: "Synthetic Works LLC", contractor_ein: "00-0003102")
    end

    def history(employee)
      EmployeeTaxIdHistory.where(company_id: employee.company_id, employee_id: employee.id).order(:id)
    end

    def sync!
      TenantScope.as_system(reason: "Spec: cutover setup sync") do
        mapping = MigrationPromotion::EmployeeMapper.new(rehearsal: rehearsal).call
        MigrationPromotion::SetupSynchronizer.new(rehearsal: rehearsal, target_company: target_company,
          actor: actor, mapping: mapping).call
      end
    end

    it "keeps the live contractor's replaced SSN and EIN and writes nothing for unchanged workers" do
      stub_w9_fingerprint_key!

      expect { sync! }.to change(EmployeeTaxIdHistory, :count).by(2)

      expect(target_contractor.reload.ssn_encrypted).to eq("000-31-0002")
      expect(target_business.reload.contractor_ein).to eq("00-0003102")
      expect(history(target_contractor).pluck(:tin_type, :tin_encrypted)).to eq([ %w[ssn 000-31-0001] ])
      expect(history(target_business).pluck(:tin_type, :tin_encrypted)).to eq([ %w[ein 00-0003101] ])
      expect(history(target_employee)).to be_empty

      expect { sync! }.not_to change(EmployeeTaxIdHistory, :count)
    end

    it "fails the sync, changing nothing, when the fingerprint key is missing (hosted production)" do
      allow(W9TinFingerprint).to receive(:key).and_raise(KeyError, "W-9 TIN fingerprint key version 1 is unavailable")

      expect do
        ApplicationRecord.transaction { sync! }
      end.to raise_error(KeyError)
      expect(target_contractor.reload.ssn_encrypted).to eq("000-31-0001")
      expect(target_business.reload.contractor_ein).to eq("00-0003101")
      expect(target_employee.reload.last_name).to eq("Existing")
      expect(target_company.employees.where(first_name: "New", last_name: "Employee")).to be_empty
      expect(EmployeeTaxIdHistory.count).to eq(0)
    end

    context "as the runtime role under enforced RLS" do
      include EnforcedRlsHelpers

      let(:connection) { ActiveRecord::Base.connection }

      it "inserts through the W-9 capture gate in system scope" do
        stub_w9_fingerprint_key!
        connection.execute("SET CONSTRAINTS ALL IMMEDIATE")
        enforce_as_runtime_role!

        sync!

        TenantScope.as_system(reason: "Spec: read retained contractor TIN") do
          expect(target_contractor.reload.ssn_encrypted).to eq("000-31-0002")
          expect(history(target_contractor)).to be_empty # no read purpose under the runtime role
          connection.execute("RESET ROLE")
          expect(history(target_contractor).pluck(:tin_type, :tin_encrypted)).to eq([ %w[ssn 000-31-0001] ])
          expect(history(target_business).pluck(:tin_type, :tin_encrypted)).to eq([ %w[ein 00-0003101] ])
        end
      end
    end
  end

  describe "W-4 elections" do
    let(:election_attributes) do
      { effective_on: Date.new(2026, 1, 1), filing_status: "single", w4_form_version: 2026,
        w4_signed_on: Date.new(2026, 1, 1), source: "staff", reason: "Synthetic W-4" }
    end

    def refresh_backup!
      backup.update_columns(test_workspace_manifest: backup.test_workspace_manifest.merge(
        "source_fingerprint" => MigrationPromotion::TargetFingerprint.call(target_company)))
    end

    def pay_with!(period, election)
      item = period.payroll_items.find_by!(employee: source_employee)
      item.update_columns(tax_rule_snapshot: { "w4" => { "election_id" => election.id, "election_source" => election.source } })
    end

    it "appends the rehearsal's elections, keeps the clean client's, and records their copies on promoted payroll" do
      live = target_employee.employee_w4_elections.create!(election_attributes.merge(company: target_company, created_by: actor))
      source_employee.employee_w4_elections.create!(election_attributes.merge(company: rehearsal))
      married = source_employee.employee_w4_elections.create!(election_attributes.merge(company: rehearsal, filing_status: "married",
        effective_on: Date.new(2026, 9, 1), w4_signed_on: Date.new(2026, 8, 28)))
      [ first_source_period, second_source_period ].each { |period| pay_with!(period, married) }
      refresh_backup!

      historical, unpaid = described_class.new(rehearsal: rehearsal, actor: actor, acknowledgement: described_class::ACKNOWLEDGEMENT,
        payment_dispositions: { first_source_period.id => "record_only", second_source_period.id => "process_in_cornerstone" }).call

      target_employee.employee_w4_elections.reset
      expect(EmployeeW4Election.exists?(live.id)).to be(true)
      expect(target_employee.employee_w4_elections.count).to eq(3)
      copy = target_employee.w4_election_on(Date.new(2026, 9, 24))
      expect(copy).to have_attributes(filing_status: "married", company_id: target_company.id)
      expect(target_employee.w4_election_on(Date.new(2026, 3, 1))).not_to eq(live)
      [ historical, unpaid ].each do |period|
        expect(period.payroll_items.find_by!(employee: target_employee).tax_rule_snapshot.dig("w4", "election_id")).to eq(copy.id)
      end
      expect { EmployeeDocumentReadiness.require_payroll_ready!(unpaid) }.not_to raise_error
    end

    it "refuses to promote while a clean-client election the rehearsal doesn't carry would govern promoted payroll" do
      target_employee.employee_w4_elections.create!(election_attributes.merge(company: target_company, created_by: actor,
        effective_on: Date.new(2026, 6, 1), w4_signed_on: Date.new(2026, 6, 1), filing_status: "head_of_household"))
      source_employee.employee_w4_elections.create!(election_attributes.merge(company: rehearsal))
      refresh_backup!

      expect { apply }.to raise_error(ArgumentError, /clean-client W-4 election would still govern payroll paid on 2026-09-10/)
      expect(target_employee.employee_w4_elections.count).to eq(1)
    end

    it "ignores a clean-client difference that ends before the first promoted pay date, and keeps both histories" do
      june = target_employee.employee_w4_elections.create!(election_attributes.merge(company: target_company, created_by: actor,
        effective_on: Date.new(2026, 6, 1), w4_signed_on: Date.new(2026, 6, 1), filing_status: "head_of_household"))
      source_employee.employee_w4_elections.create!(election_attributes.merge(company: rehearsal))
      source_employee.employee_w4_elections.create!(election_attributes.merge(company: rehearsal, filing_status: "married",
        effective_on: Date.new(2026, 9, 1), w4_signed_on: Date.new(2026, 9, 1)))
      refresh_backup!

      expect { apply }.not_to raise_error
      target_employee.employee_w4_elections.reset
      expect(target_employee.w4_election_on(Date.new(2026, 7, 1))).to eq(june)
      [ Date.new(2026, 9, 10), Date.new(2026, 9, 24), Date.new(2027, 6, 1) ].each do |date|
        expect(target_employee.w4_election_on(date)).to have_attributes(filing_status: "married", company_id: target_company.id)
      end
    end

    context "with payroll promoted before W-4 slice W4-1, which recorded the rehearsal's election id" do
      # sep_9_shape: snapshots written Sep 9–11, 2026 (f5522e8c9 until
      # 99a9f4d58) had no signed_on or source_reference keys.
      def promote_with_old_snapshot!(sep_9_shape: false, **election_overrides)
        allow($stdout).to receive(:puts)
        load Rails.root.join("db/seeds/tax_configs.rb")
        rehearsal_election = source_employee.employee_w4_elections.create!(election_attributes.merge(company: rehearsal,
          w4_dependent_credit: 2_200, additional_withholding: 15, w4_source_reference: "Synthetic signed form").merge(election_overrides))
        source_item = first_source_period.payroll_items.find_by!(employee: source_employee)
        # The calculator's own W-4 snapshot writer, as used when the rehearsal payroll was calculated.
        recorded = PayrollCalculator.for(source_employee, source_item).send(:employee_w4_snapshot)
        recorded["w4"] = recorded["w4"].except("signed_on", "source_reference") if sep_9_shape
        source_item.update_columns(tax_rule_snapshot: source_item.tax_rule_snapshot.merge(recorded))
        expect(source_item.tax_rule_snapshot.dig("w4", "election_id")).to eq(rehearsal_election.id)
        refresh_backup!

        unpaid, _historical = described_class.new(rehearsal: rehearsal, actor: actor, acknowledgement: described_class::ACKNOWLEDGEMENT,
          payment_dispositions: { first_source_period.id => "process_in_cornerstone", second_source_period.id => "record_only" }).call
        promoted = unpaid.payroll_items.find_by!(employee: target_employee)
        # The pre-W4-1 promotion copied the snapshot unchanged.
        promoted.update_columns(tax_rule_snapshot: source_item.tax_rule_snapshot)
        [ unpaid, promoted ]
      end

      it "approves when the clean client's copy of that election still governs with the same values" do
        unpaid, promoted = promote_with_old_snapshot!
        expect(promoted.tax_rule_snapshot.dig("w4", "election_id")).not_to eq(target_employee.w4_election_on(unpaid.pay_date).id)

        expect { EmployeeDocumentReadiness.require_payroll_ready!(unpaid) }.not_to raise_error
      end

      context "in the Sep 9–11 shape, without signed_on or source_reference" do
        it "approves when the governing copy has neither and every other value matches" do
          unpaid, promoted = promote_with_old_snapshot!(sep_9_shape: true, w4_signed_on: nil, w4_source_reference: nil)
          expect(promoted.tax_rule_snapshot["w4"].keys).not_to include("signed_on", "source_reference")

          expect { EmployeeDocumentReadiness.require_payroll_ready!(unpaid) }.not_to raise_error
        end

        it "still blocks when the governing copy has a signed date or source reference" do
          unpaid, = promote_with_old_snapshot!(sep_9_shape: true)

          expect { EmployeeDocumentReadiness.require_payroll_ready!(unpaid) }.to raise_error(EmployeeDocumentReadiness::BlockedError, /withholding setup/)
        end

        it "still blocks when another recorded value differs" do
          unpaid, promoted = promote_with_old_snapshot!(sep_9_shape: true, w4_signed_on: nil, w4_source_reference: nil)
          snapshot = promoted.tax_rule_snapshot
          promoted.update_columns(tax_rule_snapshot: snapshot.merge("w4" => snapshot["w4"].merge("filing_status_entered" => "married")))

          expect { EmployeeDocumentReadiness.require_payroll_ready!(unpaid) }.to raise_error(EmployeeDocumentReadiness::BlockedError, /withholding setup/)
        end

        it "still blocks a snapshot missing only one of the two keys" do
          unpaid, promoted = promote_with_old_snapshot!(w4_signed_on: nil, w4_source_reference: nil)
          snapshot = promoted.tax_rule_snapshot
          promoted.update_columns(tax_rule_snapshot: snapshot.merge("w4" => snapshot["w4"].except("signed_on")))

          expect { EmployeeDocumentReadiness.require_payroll_ready!(unpaid) }.to raise_error(EmployeeDocumentReadiness::BlockedError, /withholding setup/)
        end
      end

      it "still blocks a W-4 change made after promotion" do
        unpaid, = promote_with_old_snapshot!
        target_employee.employee_w4_elections.create!(election_attributes.merge(company: target_company, created_by: actor,
          effective_on: Date.new(2026, 9, 5), w4_signed_on: Date.new(2026, 9, 5), filing_status: "married"))

        expect { EmployeeDocumentReadiness.require_payroll_ready!(unpaid) }.to raise_error(EmployeeDocumentReadiness::BlockedError, /withholding setup/)
      end

      it "still blocks when a recorded value differs from the governing copy" do
        unpaid, promoted = promote_with_old_snapshot!
        snapshot = promoted.tax_rule_snapshot
        promoted.update_columns(tax_rule_snapshot: snapshot.merge("w4" => snapshot["w4"].merge("step3_dependent_credit" => 4_400.0)))

        expect { EmployeeDocumentReadiness.require_payroll_ready!(unpaid) }.to raise_error(EmployeeDocumentReadiness::BlockedError, /withholding setup/)
      end
    end
  end

  it "refuses to replace a mapped status event tied to paper I-9 evidence" do
    event = EmployeeStatusEvent.create!(company: target_company, employee: target_employee, event_type: "reactivated",
      previous_status: "terminated", resulting_status: "active", source: "operator", effective_date: Date.new(2026, 1, 1))
    record = EmployeeI9Record.create!(company: target_company, employee: target_employee, employment_event: event)
    mapping = MigrationPromotion::EmployeeMapper.new(rehearsal: rehearsal).call

    expect {
      MigrationPromotion::SetupSynchronizer.new(rehearsal: rehearsal, target_company: target_company,
        actor: actor, mapping: mapping).call
    }.to raise_error(ArgumentError, /cannot replace employee status history linked to paper I-9 or Guam new-hire records/)
    expect(record.reload.employment_event).to eq(event)
  end

  describe "live loans on a deduction schedule (docs/payroll/LOAN_DEDUCTION_SCHEDULES.md §8)" do
    let!(:live_loan) { scheduled_loan!(target_employee, actor: actor, name: "Live truck loan") }

    def synchronize!
      mapping = MigrationPromotion::EmployeeMapper.new(rehearsal: rehearsal).call
      MigrationPromotion::SetupSynchronizer.new(rehearsal: rehearsal, target_company: target_company,
        actor: actor, mapping: mapping).call
    end

    # R3-S1: the rehearsal's copies are every payday, so they must never replace a scheduled live loan.
    it "refuses to replace a live loan on a schedule even with no schedule history" do
      expect { synchronize! }.to raise_error(ArgumentError, /deduct on the second payday of each month/)
      expect(live_loan.reload).to have_attributes(deduction_schedule: "second_payday_of_month")
    end

    it "refuses to replace live loans with schedule entries or only schedule lines (N3, R2-S5)" do
      live_loan.update!(deduction_schedule: "every_payday")
      activation = schedule_activation!(target_company, actor)
      item = create(:payroll_item, company: target_company, employee: target_employee, pay_period: replaceable_draft)
      schedule_line!(item: item, loan: live_loan, activation: activation)
      expect { synchronize! }.to raise_error(ArgumentError, /scheduled-deduction history/)

      other = scheduled_loan!(target_employee, actor: actor, name: "Live tool loan", deduction_schedule: "every_payday")
      PayrollItemLoanScheduleLine.where(employee_loan_id: live_loan.id).delete_all
      due_entry!(other, pay_period: replaceable_draft)
      expect { synchronize! }.to raise_error(ArgumentError, /scheduled-deduction history/)
      expect(EmployeeLoan.where(id: [ live_loan.id, other.id ]).count).to eq(2)
    end
  end

  it "retains matching live retirement evidence instead of duplicating its opening balances" do
    values = { tax_year: 2026, employer_additions_before_system: 1_000, opening_balances_verified: true,
      source_reference: "Provider reconciliation", reason: "Initial annual review" }
    existing = target_employee.employee_retirement_year_inputs.create!(values.merge(company: target_company))
    source_employee.employee_retirement_year_inputs.create!(values.merge(company: rehearsal))
    mapping = MigrationPromotion::EmployeeMapper.new(rehearsal: rehearsal).call

    MigrationPromotion::SetupSynchronizer.new(rehearsal: rehearsal, target_company: target_company,
      actor: actor, mapping: mapping).call

    expect(target_employee.retirement_year_input_for(2026)).to eq(existing)
    expect(target_employee.employee_retirement_year_inputs.count).to eq(1)
  end

  it "rolls back target changes and leaves the verified backup intact when setup synchronization fails" do
    allow(MigrationPromotion::SetupSynchronizer).to receive(:new).and_raise("copy failed")

    expect { apply }.to raise_error(RuntimeError, "copy failed")

    expect(target_company.pay_periods.draft).to contain_exactly(replaceable_draft)
    expect(target_company.pay_periods.committed).to be_empty
    expect(target_employee.reload.last_name).to eq("Existing")
    expect(rehearsal.reload.test_workspace_sealed_at).to be_nil
    expect(backup.reload).to have_attributes(migration_rehearsal_status: "ready")
  end

  it "rejects accountants even when they can access both clients" do
    accountant = create(:user, company: target_company, organization: organization, role: "accountant")
    create(:company_assignment, user: accountant, company: rehearsal, workspace_access_level: "reviewer")

    expect {
      described_class.new(
        rehearsal: rehearsal,
        actor: accountant,
        acknowledgement: described_class::ACKNOWLEDGEMENT,
        payment_dispositions: {
          first_source_period.id => "record_only",
          second_source_period.id => "record_only"
        }
      ).call
    }.to raise_error(ArgumentError, /organization administrator/)
  end
end
