# frozen_string_literal: true

require "rails_helper"

# The dedicated multi-year register import demo (p3.03 #869, #818 J3.1): 2025
# history paid through June 30, 2025, no 2026 native runs, and
# payroll.register_import on for this demo company only.
RSpec.describe DemoCompany::MultiYearHistory do
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:home) { create(:company, organization: organization, name: "Firm HQ") }
  let(:admin) { create(:user, company: home, organization: organization, role: "admin") }
  let(:key) { ModuleSwitch::REGISTER_IMPORT_KEY }

  before { ActiveJob::Base.queue_adapter = :test }

  after do
    travel_back
    next unless @company

    TenantScope.with_company(@company.id) do
      HistoricalImportSourceFile.where(company_id: @company.id).find_each { |file| R2StorageService.new.delete(file.storage_key) }
    end
  end

  def seed!
    result = described_class.new(organization: organization, actor: admin).call
    @company = result.company
    @employees = @company.employees.order(:last_name).to_a
    result
  end

  def employee_22 = @employees.find { |employee| employee.last_name == "22" }

  # One already-paid period from another provider for every demo employee.
  def interim_payload(tax_year:, pay_date:, takeover_on:, provider_name: "Interim provider (demo)")
    paychecks = @employees.map do |employee|
      PriorProviderHistory::Amounts::FIELDS.index_with { "0.0" }.merge(
        "employee_id" => employee.id, "source_employee_name" => employee.full_name, "gross_pay" => "2000.0", "federal_income_tax" => "200.0",
        "social_security_tax" => "124.0", "medicare_tax" => "29.0", "net_pay" => "1647.0", "employer_social_security_tax" => "124.0",
        "employer_medicare_tax" => "29.0", "fit_taxable_wages" => "2000.0", "social_security_taxable_wages" => "2000.0", "medicare_taxable_wages" => "2000.0",
        "earnings_breakdown" => [ { "label" => "Salary", "amount" => "2000.0" } ], "pretax_deduction_breakdown" => [],
        "after_tax_deduction_breakdown" => [], "employer_contribution_breakdown" => []
      )
    end
    {
      "tax_year" => tax_year, "takeover_on" => takeover_on.iso8601, "provider_name" => provider_name,
      "same_employer_confirmed" => true, "complete_history_confirmed" => true,
      "periods" => [ { "key" => "interim-#{pay_date.iso8601}", "start_date" => pay_date.beginning_of_month.iso8601, "end_date" => pay_date.iso8601,
        "pay_date" => pay_date.iso8601, "source_reference" => "Interim provider register #{pay_date.iso8601}, page 1", "paychecks" => paychecks,
        "register_totals" => PriorProviderHistory::Amounts.totals(paychecks).slice(*PriorProviderHistory::Amounts::REGISTER_FIELDS) } ],
      "identities" => @employees.to_h { |employee| [ employee.id.to_s, { "source_name" => employee.full_name, "ssn_last4" => employee.ssn_last_four } ] }
    }
  end

  it "records 2025 history through June 30, 2025 with the historical wage base and no tax-config writes, and is safe to rerun" do
    travel_to(Time.utc(2026, 12, 7, 2))
    harbor_finch = create(:company, organization: organization, demo: true, payroll_environment: "live",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => DemoCompany::Roster::CATERING })
    tax_configs = [ AnnualTaxConfig.where(tax_year: 2025).count, TaxTable.where(tax_year: 2025).count ]

    result = seed!
    expect(result).to have_attributes(company_created: true, switch_turned_on: true, history_recorded: true)
    expect(@company).to have_attributes(name: described_class::NAME, demo: true, payroll_environment: "live", practice_copy?: false, legacy_demo?: false)
    expect(@company.test_workspace_manifest).to include("demo_fixture_key" => described_class::FIXTURE_KEY)
    onboarding = result.onboarding
    expect(onboarding).to have_attributes(status: "active", tax_year: 2025, takeover_on: Date.new(2025, 7, 1), requires_admin_activation: true)
    expect(onboarding.mid_quarter_takeover?).to be(false)
    checks = onboarding.historical_import_batch.historical_paychecks
    expect(checks.count).to eq(36)
    expect(checks.maximum(:pay_date)).to eq(Date.new(2025, 6, 30))
    expect(HistoricalYtdBridge.find_by!(prior_provider_history_onboarding: onboarding).preview_summary).to include("through_pay_date" => "2025-06-30")
    balance = HistoricalEmployeeYtdBalance.find_by!(company: @company, employee: employee_22, tax_year: 2025)
    expect(balance).to have_attributes(gross_pay: 144_000, social_security_taxable_wages: 144_000, medicare_taxable_wages: 144_000)
    expect(AnnualTaxConfig.historical_ss_wage_base(2025)).to eq(176_100)
    expect([ AnnualTaxConfig.where(tax_year: 2025).count, TaxTable.where(tax_year: 2025).count ]).to eq(tax_configs)
    expect(@company.pay_periods.where(pay_date: Date.new(2026, 1, 1)..Date.new(2026, 12, 31))).to be_empty
    expect(CompanyModuleSwitch.open.where(key: key).pluck(:company_id)).to eq([ @company.id ])
    expect(ModuleSwitch.on?(harbor_finch, key)).to be(false)
    expect(AuditLog.find_by!(action: "module_switch#turned_on", record_type: "CompanyModuleSwitch").metadata).to include("demo_setup" => true)

    again = seed!
    expect(again).to have_attributes(company_created: false, switch_turned_on: false, history_recorded: false)
    expect(again.onboarding).to eq(onboarding)
    expect(Company.where("test_workspace_manifest ->> 'demo_fixture_key' = ?", described_class::FIXTURE_KEY).count).to eq(1)
    expect(@company.employees.count).to eq(3)
  end

  it "leaves an operator's unrelated staged draft untouched when recording the 2025 demo history" do
    travel_to(Time.utc(2026, 12, 7, 2))
    existing = create(:company, organization: organization, name: described_class::NAME, demo: true, payroll_environment: "live",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => described_class::FIXTURE_KEY })
    draft = PriorProviderHistoryDraft.create!(company: existing, updated_by: admin, tax_year: 2026, step: 1,
      payload: { "tax_year" => 2026, "provider_name" => "Operator 2026 draft" })

    result = seed!
    expect(result).to have_attributes(company: existing, company_created: false, history_recorded: true)
    expect(PriorProviderHistoryDraft.find_by(id: draft.id)).to have_attributes(tax_year: 2026,
      payload: include("provider_name" => "Operator 2026 draft"))
  end

  describe "tenant scopes" do
    include EnforcedRlsHelpers

    let(:connection) { ActiveRecord::Base.connection }

    it "moves from a system scope to the demo company's scope under the NOBYPASSRLS runtime role", :rls do
      travel_to(Time.utc(2026, 12, 7, 2))
      admin
      connection.execute("SET CONSTRAINTS ALL IMMEDIATE")
      enforce_as_runtime_role!
      expect(connection.select_value("SELECT current_user")).to eq("payroll_app")

      result = described_class.new(organization: organization, actor: admin).call
      @company = result.company
      expect(result).to have_attributes(company_created: true, switch_turned_on: true, history_recorded: true)
      TenantScope.with_company(@company.id) do
        expect(PriorProviderHistoryOnboarding.pluck(:status, :tax_year)).to eq([ [ "active", 2025 ] ])
        expect(CompanyModuleSwitch.open.pluck(:key)).to eq([ key ])
        expect(HistoricalPaycheck.count).to eq(36)
      end
      TenantScope.with_company(home.id) do
        expect([ PriorProviderHistoryOnboarding.count, CompanyModuleSwitch.count, HistoricalPaycheck.count ]).to eq([ 0, 0, 0 ])
      end

      # Rerun is a no-op under the same role.
      expect(described_class.new(organization: organization, actor: admin).call).to have_attributes(company_created: false, history_recorded: false)
    end

    it "fails fast inside another tenant scope instead of writing under it" do
      [ ->(&block) { TenantScope.with_company(home.id, &block) },
        ->(&block) { TenantScope.as_system(reason: "Verify the conflicting scope guard", &block) } ].each do |scope|
        expect { scope.call { described_class.new(organization: organization, actor: admin).call } }
          .to raise_error(TenantScope::ConflictingContextError)
      end
      expect(Company.where("test_workspace_manifest ->> 'demo_fixture_key' = ?", described_class::FIXTURE_KEY)).to be_empty
    end
  end

  it "refuses anyone but an organization administrator" do
    accountant = create(:user, company: home, organization: organization, role: "accountant")
    expect { described_class.new(organization: organization, actor: accountant).call }.to raise_error(described_class::Refused)
    expect(Company.where("test_workspace_manifest ->> 'demo_fixture_key' = ?", described_class::FIXTURE_KEY)).to be_empty
  end

  it "commits a 2026 run crossing the Social Security and Additional Medicare thresholds without touching 2025, and still saves July 2025 drafts" do
    travel_to(Time.utc(2026, 12, 7, 2))
    seed!
    before_2025 = tax_year_snapshot(@company, 2025)

    run = commit_native_run!(@company, admin, @employees, start_date: Date.new(2026, 12, 1), end_date: Date.new(2026, 12, 14),
      pay_date: Date.new(2026, 12, 18), rates: { employee_22.id => 5_000_000 })
    item = run.payroll_items.find_by!(employee: employee_22)
    expect(item.gross_pay).to be > 200_000
    expect(item.social_security_taxable_wages).to eq(184_500)
    expect(item.additional_medicare_taxable_wages).to eq(item.medicare_taxable_wages - 200_000)
    expect(run).to be_committed
    expect(EmployeeYtdTotal.where(employee: employee_22).pluck(:year)).to eq([ 2026 ])
    expect(tax_year_snapshot(@company, 2025)).to eq(before_2025)

    july = @company.pay_periods.build(start_date: Date.new(2025, 7, 1), end_date: Date.new(2025, 7, 15), pay_date: Date.new(2025, 7, 15), status: "draft")
    expect(july).to be_valid
    july.save!
    june = @company.pay_periods.build(start_date: Date.new(2025, 6, 16), end_date: Date.new(2025, 6, 30), pay_date: Date.new(2025, 7, 3), status: "draft")
    expect(june).not_to be_valid
    expect(june.errors[:start_date]).to include(/06\/30\/2025/)
    expect(tax_year_snapshot(@company, 2025).except(:runs)).to eq(before_2025.except(:runs))
  end

  it "saves a July 2025 draft while a 2026 prior-provider batch is active, without touching 2025 history" do
    travel_to(Time.utc(2026, 12, 7, 2))
    seed!
    before_2025 = tax_year_snapshot(@company, 2025)
    onboarding_2026 = convert_history(@company, admin, interim_payload(tax_year: 2026, pay_date: Date.new(2026, 1, 15), takeover_on: Date.new(2026, 2, 1)))
    activate_history(onboarding_2026, admin)
    expect(onboarding_2026.reload).to have_attributes(status: "active", tax_year: 2026, requires_admin_activation: true)
    expect(HistoricalImportBatch.find(onboarding_2026.historical_import_batch_id)).to be_locked

    july = @company.pay_periods.build(start_date: Date.new(2025, 7, 1), end_date: Date.new(2025, 7, 15), pay_date: Date.new(2025, 7, 15), status: "draft")
    expect(july).to be_valid
    july.save!
    expect(tax_year_snapshot(@company, 2025).except(:runs)).to eq(before_2025.except(:runs))
    expect(HistoricalYtdBridge.where(company: @company, status: "applied").count).to eq(2)
    # The 2026 boundary still bounds 2026 runs.
    expect(@company.pay_periods.build(start_date: Date.new(2026, 1, 10), end_date: Date.new(2026, 1, 24), pay_date: Date.new(2026, 1, 28), status: "draft"))
      .not_to be_valid
  end

  # #818 J3.1: committed 2026 payroll, then January 2027 prior-provider history
  # imported, activated, reversed before any 2027 commitment and activated
  # again, using only the historical 2027 wage base (no 2027 tax rows).
  it "imports, activates, reverses and re-activates January 2027 history beside committed 2026 payroll without interfering with 2026 or 2025" do
    travel_to(Time.utc(2026, 12, 7, 2))
    seed!
    commit_native_run!(@company, admin, @employees, start_date: Date.new(2026, 12, 1), end_date: Date.new(2026, 12, 14), pay_date: Date.new(2026, 12, 18),
      rates: { employee_22.id => 288_000 })
    before = { 2025 => tax_year_snapshot(@company, 2025), 2026 => tax_year_snapshot(@company, 2026) }
    accountant = create(:user, company: home, organization: organization, role: "accountant")
    CompanyAssignment.create!(user: accountant, company: @company, granted_by: admin)

    travel_to(Time.utc(2027, 2, 10, 2))
    expect([ TaxTable.where(tax_year: 2027).count, AnnualTaxConfig.where(tax_year: 2027).count ]).to eq([ 0, 0 ])
    expect(AnnualTaxConfig.historical_ss_wage_base(2027)).to eq(AnnualTaxConfig::HISTORICAL_SS_WAGE_BASES.fetch(2027))
    payload = interim_payload(tax_year: 2027, pay_date: Date.new(2027, 1, 15), takeover_on: Date.new(2027, 2, 1))

    onboarding = convert_history(@company, accountant, payload)
    expect(onboarding).to have_attributes(tax_year: 2027, requires_admin_activation: true)
    expect { activate_history(onboarding, accountant) }.to raise_error(PriorProviderHistory::Authorization::NotAuthorized)
    activate_history(onboarding, admin)
    expect(onboarding.reload.status).to eq("active")
    expect(employee_22.reload.ytd_totals_before(year: 2027, pay_date: Date.new(2027, 12, 31), pay_period_id: 0)[:gross_pay]).to eq(2_000)
    expect(employee_22.ytd_totals_before(year: 2026, pay_date: Date.new(2027, 1, 1), pay_period_id: 0)[:gross_pay]).to eq(12_000)
    expect(tax_year_snapshot(@company, 2026)).to eq(before[2026])
    expect(tax_year_snapshot(@company, 2025)).to eq(before[2025])

    reverse_history(onboarding, admin)
    expect(onboarding.reload.status).to eq("reversed")
    expect(employee_22.reload.ytd_totals_before(year: 2027, pay_date: Date.new(2027, 12, 31), pay_period_id: 0)[:gross_pay]).to eq(0)
    expect(tax_year_snapshot(@company, 2026)).to eq(before[2026])
    expect(tax_year_snapshot(@company, 2025)).to eq(before[2025])
    expect(@company.pay_periods.build(start_date: Date.new(2027, 2, 1), end_date: Date.new(2027, 2, 14), pay_date: Date.new(2027, 2, 18), status: "draft"))
      .not_to be_valid

    # Recorded again after the undo and activated: the 2027 hold lifts.
    again = convert_history(@company, accountant, payload)
    expect(again).to have_attributes(tax_year: 2027, status: "converted", requires_admin_activation: true)
    activate_history(again, admin)
    expect(again.reload.status).to eq("active")
    expect(PriorProviderHistoryOnboarding.unresolved_reversed_for(@company.id, tax_year: 2027)).not_to exist
    expect(employee_22.reload.ytd_totals_before(year: 2027, pay_date: Date.new(2027, 12, 31), pay_period_id: 0)[:gross_pay]).to eq(2_000)
    expect(@company.pay_periods.build(start_date: Date.new(2027, 2, 1), end_date: Date.new(2027, 2, 14), pay_date: Date.new(2027, 2, 18), status: "draft"))
      .to be_valid
    expect(tax_year_snapshot(@company, 2026)).to eq(before[2026])
    expect(tax_year_snapshot(@company, 2025)).to eq(before[2025])
    expect([ TaxTable.where(tax_year: 2027).count, AnnualTaxConfig.where(tax_year: 2027).count ]).to eq([ 0, 0 ])
  end
end
