# frozen_string_literal: true

require "rails_helper"

# p4.07 (#999) used to let only the organization's practice company turn Phone
# clock on, and only inside the isolated Oregon rehearsal, because the switch
# was demo-only. Phone clock is generally available now (docs/TIMEKEEPING_PHONE_CLOCK_GA.md):
# the practice company turns it on through the same go-live gates as any other
# company, in the rehearsal or anywhere else, and the Staff Time History import
# (#841) only needs it on.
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

  def turn_on_phone_clock(target = company, user = actor)
    described_class.turn_on!(target, phone_clock, actor: user, expected_id: nil, checks: phone_clock_checks,
      session_claims: session_claims)
  end

  def import_history(target = company)
    manifest, chunks = history_export([ history_chunk("p407-guard", 0, entries: [ history_entry(1) ]) ], export_id: "p407-guard")
    import_history!(target, actor, manifest, chunks)
  end

  it "keeps only the still-dark keys demo-only, with no rehearsal exception left" do
    expect(described_class::DEMO_ONLY_KEYS).to eq(%w[timekeeping.cutoff_controls payroll.certified_payroll])
    expect(described_class.const_defined?(:REHEARSAL_PRACTICE_KEYS)).to be(false)
    expect(described_class).not_to respond_to(:rehearsal_practice_key?)
  end

  it "needs the same go-live gates for the practice company in the rehearsal and anywhere else" do
    refusing_envs.merge("rehearsal" => rehearsal).each do |name, env|
      with_env(env)
      expect(described_class.demo_only_refused?(company, phone_clock)).to be(false), name
      expect { described_class.turn_on!(company, phone_clock, actor: actor, expected_id: nil, checks: phone_clock_checks) }
        .to raise_error(described_class::StepUpRequired), name
      expect(CompanyModuleSwitch.where(company: company, key: phone_clock)).to be_empty, name
    end
  end

  it "turns Phone clock on for the practice company, and the history import only needs it on" do
    with_env(rehearsal)
    expect(RehearsalDeployment.rehearsal_time_history_allowed?).to be(true)

    expect(turn_on_phone_clock).to be_open
    expect(described_class.on?(company, phone_clock)).to be(true)
    expect(import_history).to have_attributes(status: "completed", chunk_count: 1)

    # An ordinary live company turns it on the same way: nothing is practice-company specific.
    other = create(:company, organization: organization, payroll_environment: "live")
    other_actor = create(:user, company: other, organization: organization, role: "org_admin")
    Timekeeping::PolicySettings.record_wording_approval!(company: other, actor: other_actor, note: "Client approved the wording",
      expected_version: Timekeeping::PolicySettings.for(other).version)
    expect(turn_on_phone_clock(other, other_actor)).to be_open
  end

  it "stays off, and the import refuses, while the switch is off" do
    with_env(rehearsal)
    expect(described_class.on?(company, phone_clock)).to be(false)
    expect { import_history }.to raise_error(described_class::Off)
    expect(TimekeepingHistoryImport.where(company_id: company.id)).to be_empty
  end

  it "still needs the client's recorded wording approval in the rehearsal" do
    Timekeeping::PolicySettings.record_wording_approval!(company: company, actor: actor, approved: false,
      expected_version: Timekeeping::PolicySettings.for(company).version)
    with_env(rehearsal)
    expect { turn_on_phone_clock }
      .to raise_error(described_class::Invalid, Timekeeping::PolicySettings::KIOSK_WORDING_APPROVAL_BLOCKER)
  end
end
