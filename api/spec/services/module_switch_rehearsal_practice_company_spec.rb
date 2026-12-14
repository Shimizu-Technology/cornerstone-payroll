# frozen_string_literal: true

require "rails_helper"

# p4.07 (#999): the isolated Oregon rehearsal has no live Clerk session, so no
# second factor can be verified there. Phone clock is generally available
# (docs/TIMEKEEPING_PHONE_CLOCK_GA.md) and every other company, and production,
# turn it on through ModuleSwitch.turn_on! with a verified second factor.
# ModuleSwitch.turn_on_for_rehearsal! is the one fail-closed exception: the
# organization's practice company, only while the rehearsal conditions hold
# (RehearsalDeployment.rehearsal_time_history_allowed?), with every other gate
# (plan, wording approval, single clock) intact.
RSpec.describe ModuleSwitch do
  let(:phone_clock) { Timekeeping::PhoneClock::SWITCH_KEY }
  let(:organization) { create(:organization) }
  let(:company) { create(:company, organization: organization, payroll_environment: "live") }
  let(:actor) { create(:user, company: company, organization: organization, role: "org_admin") }
  let(:production_host) { "ep-production-000004.us-west-2.aws.neon.tech" }
  let(:rehearsal) do
    { "DEPLOYMENT_ENV" => "rehearsal", "TAX_REHEARSAL_MODE" => "isolated_oregon", "PRODUCTION_DATABASE_HOSTS" => production_host,
      "DATABASE_URL" => "postgresql://payroll@ep-rehearsal-000003.us-west-2.aws.neon.tech/payroll_rehearsal" }
  end
  let(:session_claims) { { "sub" => "user_admin", "iat" => Time.current.to_i, "fva" => [ 0, 0 ], "two_factor_enabled" => true } }
  let(:process_env) { ENV.to_h.except(*rehearsal.keys, "RLS_DATABASE_URL", "MIGRATION_DATABASE_URL") }
  # A synthetic connected database, so the specs don't depend on how the
  # test database is reached (a TCP host or a Unix socket).
  let(:connected_host) { "ep-prod-connected.us-west-2.aws.neon.tech" }

  before do
    allow(RehearsalDeployment).to receive(:connected_database_config).and_return(host: connected_host, database: "payroll")
    setting = ClientProfitabilitySetting.for(organization)
    setting.practice_company = company
    setting.save!
    Timekeeping::PolicySettings.record_wording_approval!(company: company, actor: actor, note: "Client approved the wording",
      expected_version: Timekeeping::PolicySettings.for(company).version)
  end

  let(:phone_clock_checks) { described_class::CHECKS.fetch(phone_clock).transform_values { "Verified fixture" } }

  def with_env(values)
    stub_const("ENV", process_env.merge(values.compact))
  end

  def refusing_envs
    {
      "production" => rehearsal.merge("DEPLOYMENT_ENV" => "production"),
      "staging" => rehearsal.merge("DEPLOYMENT_ENV" => "staging"),
      "local" => rehearsal.merge("DEPLOYMENT_ENV" => "local"),
      "no deployment" => rehearsal.except("DEPLOYMENT_ENV"),
      "missing TAX_REHEARSAL_MODE" => rehearsal.except("TAX_REHEARSAL_MODE"),
      "another TAX_REHEARSAL_MODE" => rehearsal.merge("TAX_REHEARSAL_MODE" => "isolated"),
      "empty PRODUCTION_DATABASE_HOSTS" => rehearsal.merge("PRODUCTION_DATABASE_HOSTS" => ""),
      "missing PRODUCTION_DATABASE_HOSTS" => rehearsal.except("PRODUCTION_DATABASE_HOSTS"),
      "DATABASE_URL on a production host" => rehearsal.merge("DATABASE_URL" => "postgresql://payroll@#{production_host}/payroll"),
      "RLS_DATABASE_URL on a pooled production host" =>
        rehearsal.merge("RLS_DATABASE_URL" => "postgresql://app@ep-production-000004-pooler.us-west-2.aws.neon.tech/payroll"),
      "the connected database on a production host" => rehearsal.merge("PRODUCTION_DATABASE_HOSTS" => "#{production_host},#{connected_host}")
    }
  end

  def import_history(target = company)
    manifest, chunks = history_export([ history_chunk("p407-guard", 0, entries: [ history_entry(1) ]) ], export_id: "p407-guard")
    import_history!(target, actor, manifest, chunks)
  end

  def turn_on_for_rehearsal(target = company, user = actor)
    described_class.turn_on_for_rehearsal!(target, actor: user, expected_id: nil)
  end

  it "keeps only the still-dark keys demo-only, with no rehearsal exception in the demo-only rules" do
    expect(described_class::DEMO_ONLY_KEYS).to eq(%w[timekeeping.cutoff_controls payroll.certified_payroll])
    expect(described_class.const_defined?(:REHEARSAL_PRACTICE_KEYS)).to be(false)
    expect(described_class).not_to respond_to(:rehearsal_practice_key?)
  end

  it "never lets the rehearsal skip the second factor on the ordinary turn-on, in any environment" do
    refusing_envs.merge("rehearsal" => rehearsal).each do |name, env|
      with_env(env)
      expect { described_class.turn_on!(company, phone_clock, actor: actor, expected_id: nil, checks: phone_clock_checks) }
        .to raise_error(described_class::StepUpRequired), name
      expect(CompanyModuleSwitch.where(company: company, key: phone_clock)).to be_empty, name
    end
  end

  it "turns Phone clock on for the practice company in the rehearsal without a second factor, and the import then runs" do
    with_env(rehearsal)
    expect(RehearsalDeployment.rehearsal_time_history_allowed?).to be(true)

    activation = turn_on_for_rehearsal
    expect(activation).to be_open
    expect(activation.checks.map { |check| check["key"] }).to eq(%w[workweek_and_breaks walkthrough])
    expect(activation.checks.map { |check| check["result"] }).to all(start_with("Rehearsal-only readiness override"))
    expect(described_class.on?(company, phone_clock)).to be(true)
    expect(AuditLog.find_by!(action: "module_switch#turned_on", record_id: activation.id).metadata)
      .to include("rehearsal_setup" => true, "second_factor_waived_for_rehearsal" => true)
    expect(import_history).to have_attributes(status: "completed", chunk_count: 1)
  end

  it "refuses outside the isolated rehearsal, and anywhere a production database could be reached" do
    refusing_envs.each do |name, env|
      with_env(env)
      expect(RehearsalDeployment.rehearsal_time_history_allowed?).to be(false), name
      expect { turn_on_for_rehearsal }.to raise_error(described_class::Forbidden, described_class::PHONE_CLOCK_REHEARSAL_ONLY_ERROR), name
    end
    expect(CompanyModuleSwitch.where(company: company, key: phone_clock)).to be_empty
  end

  it "refuses every company that isn't the live practice company" do
    with_env(rehearsal)
    other = create(:company, organization: organization, payroll_environment: "live")
    other_actor = create(:user, company: other, organization: organization, role: "org_admin")
    expect { turn_on_for_rehearsal(other, other_actor) }
      .to raise_error(described_class::Forbidden, described_class::PHONE_CLOCK_REHEARSAL_ONLY_ERROR)

    demo = create_live_demo_company(organization: organization)
    expect { turn_on_for_rehearsal(demo) }.to raise_error(described_class::Forbidden, described_class::PHONE_CLOCK_REHEARSAL_ONLY_ERROR)

    TenantScope.as_system(reason: "Spec: deactivate the practice company") { company.update_columns(active: false) }
    expect { turn_on_for_rehearsal }.to raise_error(described_class::Forbidden, described_class::PHONE_CLOCK_REHEARSAL_ONLY_ERROR)
    expect(CompanyModuleSwitch.where(key: phone_clock, company_id: [ company.id, other.id, demo.id ])).to be_empty
  end

  it "has no way to turn on any other key" do
    expect { described_class.turn_on_for_rehearsal!(company, actor: actor, expected_id: nil, key: "hr.checklists") }
      .to raise_error(ArgumentError)
  end

  it "keeps the wording approval and single-clock gates in the rehearsal" do
    with_env(rehearsal)
    Timekeeping::PolicySettings.record_wording_approval!(company: company, actor: actor, approved: false,
      expected_version: Timekeeping::PolicySettings.for(company).version)
    expect { turn_on_for_rehearsal }
      .to raise_error(described_class::Invalid, Timekeeping::PolicySettings::KIOSK_WORDING_APPROVAL_BLOCKER)

    Timekeeping::PolicySettings.record_wording_approval!(company: company, actor: actor, note: "Client approved the wording",
      expected_version: Timekeeping::PolicySettings.for(company).version)
    create(:time_tracking_source, company: company, source_type: "cornerstone_tax")
    expect { turn_on_for_rehearsal }.to raise_error(described_class::Invalid, described_class::PHONE_CLOCK_SINGLE_CLOCK_BLOCKER)
  end

  it "needs firm staff who may administer the company, like every switch change" do
    with_env(rehearsal)
    outsider = create(:user, company: nil, organization: organization, role: :tax_only)
    expect { turn_on_for_rehearsal(company, outsider) }.to raise_error(described_class::Forbidden)
  end

  it "replaces a pre-GA row the same way and reads off again once the rehearsal conditions stop holding" do
    with_env(rehearsal)
    stray = CompanyModuleSwitch.create!(company: company, key: phone_clock, turned_on_at: 1.day.ago, turned_on_by: actor)
    expect(described_class.on?(company, phone_clock)).to be(false)

    activation = described_class.turn_on_for_rehearsal!(company, actor: actor, expected_id: stray.id)
    expect(activation).to be_open
    expect(stray.reload).not_to be_open

    # The row has readiness results, so it is an ordinary activation: it stays on wherever it is read.
    with_env(rehearsal.merge("DEPLOYMENT_ENV" => "production"))
    expect(described_class.on?(company, phone_clock)).to be(true)
  end
end
