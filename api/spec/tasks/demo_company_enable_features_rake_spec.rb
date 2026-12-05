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
        additional_medicare_rate: 0.009, additional_medicare_threshold: 200_000, is_active: true).tap do |config|
        AnnualTaxConfig::OFFICIAL_2026_WITHHOLDING.each do |status, data|
          filing = create(:filing_status_config, annual_tax_config: config, filing_status: status, standard_deduction: data.fetch(:adjustment))
          data.fetch(:standard).each_with_index do |(min_inc, max_inc, rate), idx|
            create(:tax_bracket, filing_status_config: filing, bracket_order: idx + 1, min_income: min_inc, max_income: max_inc, rate: rate)
          end
        end
      end
  end

  let(:organization) { create(:organization, client_limit: 5) }
  let!(:live_company) { create(:company, organization: organization, name: "Live Client") }
  let!(:admin) { create(:user, company: live_company, organization: organization, role: "admin") }
  let(:uploaded_keys) { [] }

  before do
    allow(PayrollBusinessClock).to receive(:today).and_return(Date.new(2026, 12, 3))
    Rails.application.load_tasks unless Rake::Task.task_defined?("demo_company:enable_features")
    Rake::Task["demo_company:enable_features"].reenable
    Rake::Task["demo_company:enable_all_harbor_finch"].reenable
    allow(Rails).to receive(:cache).and_return(ActiveSupport::Cache::MemoryStore.new)
    allow(Resend::Emails).to receive(:send).and_raise("Demo setup must never send outbound email")
    original_upload = R2StorageService.instance_method(:upload_immutable_private)
    keys = uploaded_keys
    allow_any_instance_of(R2StorageService).to receive(:upload_immutable_private) do |service, key, *args, **kwargs|
      keys << key
      original_upload.bind_call(service, key, *args, **kwargs)
    end
  end

  after do
    uploaded_keys.uniq.each do |key|
      FileUtils.rm_f(R2StorageService::LOCAL_STORAGE_ROOT.join(key))
    end
  end

  def with_env(overrides)
    originals = overrides.keys.index_with { |k| ENV[k] }
    overrides.each { |k, v| v.nil? ? ENV.delete(k) : ENV[k] = v }
    yield
  ensure
    originals.each { |k, v| v.nil? ? ENV.delete(k) : ENV[k] = v }
  end

  it "runs demo_company:enable_features (positional and env args), refuses non-demo with stderr and exit 1, and enables all three Harbor Finch companies under RLS raise" do
    expect(RlsContextGuard.mode).to eq("raise")

    seed_result = Current.set(user: admin) do
      DemoCompany::Seed.new(organization: organization, actor: admin, include_lifecycle_showcase: true).call
    end
    kitchen = seed_result.companies.find { |c| c.test_workspace_manifest["demo_fixture_key"] == DemoCompany::Roster::KITCHEN }
    catering = seed_result.companies.find { |c| c.test_workspace_manifest["demo_fixture_key"] == DemoCompany::Roster::CATERING }
    market = seed_result.companies.find { |c| c.test_workspace_manifest["demo_fixture_key"] == DemoCompany::Roster::MARKET }

    TenantScope.as_system(reason: "Convert seeded Kitchen and Catering to demo flag in test transaction") do
      [ kitchen, catering ].each do |demo|
        ApplicationRecord.connection.select_value(
          ApplicationRecord.sanitize_sql_array([ "SELECT convert_demo_company_to_flag(?, ?, ?)", demo.id, admin.id, Time.current ])
        )
      end
    end

    # Non-demo refusal via rake task prints exact refusal to stderr and exits with code 1.
    with_env("REASON" => nil) do
      expect do
        expect do
          Rake::Task["demo_company:enable_features"].invoke(live_company.id.to_s, admin.id.to_s)
        end.to raise_error(SystemExit) { |exit_error| expect(exit_error.status).to eq(1) }
      end.to output("FAIL  demo_company:enable_features Refusing to enable demo features for Live Client: it is not a demo company\n").to_stderr

      # Single new-shape demo company via positional args (without proxy secret: 13 enabled including filing_corrections_and_notices, 6 left off including hr.w4_assisted_signing).
      Rake::Task["demo_company:enable_features"].reenable
      with_env(AssistedW4ProxyIp::SECRET_ENV => nil, "REQUIRE_MFA" => "false") do
        expect do
          Rake::Task["demo_company:enable_features"].invoke(kitchen.id.to_s, admin.id.to_s)
        end.to output(
          a_string_matching(/OK    demo_company:enable_features company_id=#{kitchen.id} .*enabled=13 already_on=0 left_off=6 w4_ceremonies_created=2/)
            .and(matching(/W-4 go-live gates \(W4GoLiveGates\.for\):/))
            .and(matching(/\[self_service\]/))
            .and(matching(/FAIL\s+w4_mfa\s+.*\[w4_mfa_not_enforced\]/))
            .and(matching(/\[assisted_in_person\]/))
            .and(matching(/FAIL\s+assisted_proxy\s+.*\[w4_assisted_proxy_unavailable\]/))
        ).to_stdout
      end

      # Idempotent rerun via ENV variables (COMPANY_ID, ACTOR_ID).
      Rake::Task["demo_company:enable_features"].reenable
      with_env("COMPANY_ID" => kitchen.id.to_s, "ACTOR_ID" => admin.id.to_s, AssistedW4ProxyIp::SECRET_ENV => nil, "REQUIRE_MFA" => "false") do
        expect do
          Rake::Task["demo_company:enable_features"].invoke
        end.to output(/OK    demo_company:enable_features company_id=#{kitchen.id} .*enabled=0 already_on=13 left_off=6 w4_ceremonies_created=0/).to_stdout
      end

      # Convenience task via ENV variables across all three Harbor Finch companies with proxy secret configured.
      Rake::Task["demo_company:enable_all_harbor_finch"].reenable
      with_env("ORGANIZATION_ID" => organization.id.to_s, "ACTOR_ID" => admin.id.to_s, AssistedW4ProxyIp::SECRET_ENV => "test-proxy-secret", "REQUIRE_MFA" => "false") do
        expect do
          Rake::Task["demo_company:enable_all_harbor_finch"].invoke
        end.to output(
          a_string_matching(/OK    demo_company:enable_all_harbor_finch company_id=#{kitchen.id} .*enabled=1 already_on=13 left_off=5/)
            .and(matching(/OK    demo_company:enable_all_harbor_finch company_id=#{catering.id} .*enabled=14 already_on=0 left_off=5/))
            .and(matching(/OK    demo_company:enable_all_harbor_finch company_id=#{market.id} .*enabled=13 already_on=0 left_off=6/))
            .and(matching(/PASS\s+assisted_proxy\s+/))
            .and(matching(/Legacy demo shape/))
        ).to_stdout
      end
    end
  end

  it "reports ModuleSwitch::Conflict through the FAIL path with exit code 1 for both tasks" do
    demo = create(:company,
      organization: organization,
      name: "Conflict Demo Co",
      payroll_environment: "live",
      demo: true,
      pay_frequency: "biweekly",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => DemoCompany::Roster::KITCHEN })

    conflict_message = "This module changed. Reload its status and try again."
    allow_any_instance_of(DemoCompany::EnableFeatures).to receive(:call).and_raise(ModuleSwitch::Conflict, conflict_message)

    with_env("REASON" => nil) do
      expect do
        expect do
          Rake::Task["demo_company:enable_features"].invoke(demo.id.to_s, admin.id.to_s)
        end.to raise_error(SystemExit) { |exit_error| expect(exit_error.status).to eq(1) }
      end.to output("FAIL  demo_company:enable_features #{conflict_message}\n").to_stderr

      Rake::Task["demo_company:enable_all_harbor_finch"].reenable
      expect do
        expect do
          Rake::Task["demo_company:enable_all_harbor_finch"].invoke(organization.id.to_s, admin.id.to_s)
        end.to raise_error(SystemExit) { |exit_error| expect(exit_error.status).to eq(1) }
      end.to output("FAIL  demo_company:enable_all_harbor_finch #{conflict_message}\n").to_stderr
    end
  end
end
