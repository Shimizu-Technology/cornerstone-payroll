# frozen_string_literal: true

require "rails_helper"
require "rake"

RSpec.describe "demo_company:enable_features rake tasks", :rls do
  let!(:tax_tables) do
    %w[single married].map do |status|
      TaxTable.find_by(tax_year: 2026, filing_status: status) ||
        create(:tax_table, tax_year: 2026, filing_status: status)
    end
  end
  let!(:annual_config) do
    AnnualTaxConfig.find_by(tax_year: 2026) ||
      create(:annual_tax_config, tax_year: 2026, ss_wage_base: 184_500, ss_rate: 0.062, medicare_rate: 0.0145,
        additional_medicare_rate: 0.009, additional_medicare_threshold: 200_000, is_active: false).tap do |config|
        %w[single married].each do |status|
          filing = create(:filing_status_config, annual_tax_config: config, filing_status: status, standard_deduction: 0)
          create(:tax_bracket, filing_status_config: filing, bracket_order: 1, min_income: 0, max_income: nil, rate: 0.10)
        end
      end
  end

  let(:organization) { create(:organization, client_limit: 5) }
  let!(:live_company) { create(:company, organization: organization, name: "Live Client") }
  let!(:admin) { create(:user, company: live_company, organization: organization, role: "admin") }

  before do
    Rails.application.load_tasks unless Rake::Task.task_defined?("demo_company:enable_features")
    Rake::Task["demo_company:enable_features"].reenable
    Rake::Task["demo_company:enable_all_harbor_finch"].reenable
    allow(Rails).to receive(:cache).and_return(ActiveSupport::Cache::MemoryStore.new)
    allow(Resend::Emails).to receive(:send).and_raise("Demo setup must never send outbound email")
  end

  after do
    FileUtils.rm_rf(R2StorageService::LOCAL_STORAGE_ROOT.join("historical-payroll"))
    FileUtils.rm_rf(R2StorageService::LOCAL_STORAGE_ROOT.join("signed_forms"))
  end

  it "runs demo_company:enable_features with positional args, refuses non-demo, and runs demo_company:enable_all_harbor_finch under RLS raise" do
    expect(RlsContextGuard.mode).to eq("raise")

    seed_result = Current.set(user: admin) do
      DemoCompany::Seed.new(organization: organization, actor: admin, include_lifecycle_showcase: true).call
    end
    kitchen = seed_result.companies.find { |c| c.test_workspace_manifest["demo_fixture_key"] == DemoCompany::Roster::KITCHEN }
    catering = seed_result.companies.find { |c| c.test_workspace_manifest["demo_fixture_key"] == DemoCompany::Roster::CATERING }

    TenantScope.as_system(reason: "Convert seeded Kitchen and Catering to demo flag in test transaction") do
      [ kitchen, catering ].each do |demo|
        ApplicationRecord.connection.select_value(
          ApplicationRecord.sanitize_sql_array([ "SELECT convert_demo_company_to_flag(?, ?, ?)", demo.id, admin.id, Time.current ])
        )
      end
    end

    # Non-demo refusal via rake task
    expect do
      Rake::Task["demo_company:enable_features"].invoke(live_company.id.to_s, admin.id.to_s)
    end.to raise_error(SystemExit)

    # Single demo company via positional args
    Rake::Task["demo_company:enable_features"].reenable
    expect do
      Rake::Task["demo_company:enable_features"].invoke(kitchen.id.to_s, admin.id.to_s)
    end.to output(/OK    demo_company:enable_features company_id=#{kitchen.id} .*enabled=13 already_on=0 reserved_off=5 w4_ceremonies_created=2/).to_stdout

    # Idempotent rerun via rake task
    Rake::Task["demo_company:enable_features"].reenable
    expect do
      Rake::Task["demo_company:enable_features"].invoke(kitchen.id.to_s, admin.id.to_s)
    end.to output(/OK    demo_company:enable_features company_id=#{kitchen.id} .*enabled=0 already_on=13 reserved_off=5 w4_ceremonies_created=0/).to_stdout

    # Convenience task across all Harbor Finch companies
    expect do
      Rake::Task["demo_company:enable_all_harbor_finch"].invoke(organization.id.to_s, admin.id.to_s)
    end.to output(/OK    demo_company:enable_all_harbor_finch company_id=#{catering.id} .*enabled=13/).to_stdout
  end
end
