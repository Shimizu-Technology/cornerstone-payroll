# frozen_string_literal: true

require "rails_helper"

# p4.07 (#999): Phone clock stays demo-only (ModuleSwitch::DEMO_ONLY_KEYS)
# everywhere but the isolated Oregon rehearsal, where only the organization's
# live practice company may turn it on so the Staff Time History import
# (#841) can run. Every other deployment, a missing rehearsal mode, an empty
# PRODUCTION_DATABASE_HOSTS or a Payroll database on it keeps refusing.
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

  it "keeps DEMO_ONLY_KEYS as they were" do
    expect(described_class::DEMO_ONLY_KEYS).to eq(%w[timekeeping.phone_clock timekeeping.cutoff_controls payroll.certified_payroll])
    expect(described_class::REHEARSAL_PRACTICE_KEYS).to eq(%w[timekeeping.phone_clock])
  end

  it "refuses Phone clock on a live practice company outside the isolated rehearsal, for turning on and for the history import" do
    refusing_envs.each do |name, env|
      with_env(env)
      expect(RehearsalDeployment.rehearsal_time_history_allowed?).to be(false), name
      expect { described_class.turn_on!(company, phone_clock, actor: actor, expected_id: nil) }
        .to raise_error(described_class::Invalid, described_class.demo_only_blocker(phone_clock)), name
    end
    expect(CompanyModuleSwitch.where(company: company, key: phone_clock)).to be_empty

    # Even a stray open row stays switched off, and the importer refuses.
    CompanyModuleSwitch.create!(company: company, key: phone_clock, turned_on_at: Time.current, turned_on_by: actor)
    refusing_envs.each do |name, env|
      with_env(env)
      expect(described_class.on?(company, phone_clock)).to be(false), name
      expect(described_class.enabled_company_ids([ company ], phone_clock)).to be_empty
      expect { TenantScope.with_company(company.id) { described_class.with_open!(company, phone_clock) { raise "unexpected write" } } }
        .to raise_error(described_class::Off)
      expect { import_history }.to raise_error(described_class::Off), name
    end
    expect(TimekeepingHistoryImport.where(company_id: company.id)).to be_empty
  end

  it "allows Phone clock only for the practice company when every rehearsal condition holds" do
    with_env(rehearsal)
    expect(RehearsalDeployment.rehearsal_time_history_allowed?).to be(true)
    expect(described_class.demo_only_refused?(company, phone_clock)).to be(false)

    # Another live company, and certified payroll, stay demo-only.
    other = create(:company, organization: organization, payroll_environment: "live")
    expect(described_class.demo_only_refused?(other, phone_clock)).to be(true)
    expect { described_class.turn_on!(other, phone_clock, actor: create(:user, company: other, organization: organization, role: "org_admin"), expected_id: nil) }
      .to raise_error(described_class::Invalid, described_class.demo_only_blocker(phone_clock))
    expect { described_class.turn_on!(company, described_class::CERTIFIED_PAYROLL_KEY, actor: actor, expected_id: nil) }
      .to raise_error(described_class::Invalid, described_class.demo_only_blocker(described_class::CERTIFIED_PAYROLL_KEY))

    activation = described_class.turn_on!(company, phone_clock, actor: actor, expected_id: nil)
    expect(activation).to be_open
    expect(described_class.on?(company, phone_clock)).to be(true)
    import = import_history
    expect(import).to have_attributes(status: "completed", chunk_count: 1)

    # The same open switch is off again the moment the rehearsal conditions don't hold.
    with_env(rehearsal.merge("DEPLOYMENT_ENV" => "production"))
    expect(described_class.on?(company, phone_clock)).to be(false)
    expect { import_history }.to raise_error(described_class::Off)
  end

  it "still needs the client's recorded wording approval in the rehearsal" do
    Timekeeping::PolicySettings.record_wording_approval!(company: company, actor: actor, approved: false,
      expected_version: Timekeeping::PolicySettings.for(company).version)
    with_env(rehearsal)
    expect { described_class.turn_on!(company, phone_clock, actor: actor, expected_id: nil) }
      .to raise_error(described_class::Invalid, Timekeeping::PolicySettings::KIOSK_WORDING_APPROVAL_BLOCKER)
  end
end
