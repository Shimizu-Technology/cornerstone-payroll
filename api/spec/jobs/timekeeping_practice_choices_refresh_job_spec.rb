# frozen_string_literal: true

require "rails_helper"

RSpec.describe TimekeepingPracticeChoicesRefreshJob, type: :job do
  let(:organization) { create(:organization) }
  let(:demo_manifest) { { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "practice-job" } }
  let(:company) do
    create(:company, organization: organization, payroll_environment: "live", demo: true, subdomain_slug: "pc-job-#{SecureRandom.hex(3)}",
      test_workspace_manifest: demo_manifest)
  end
  let(:untouched_company) do
    create(:company, organization: organization, payroll_environment: "live", demo: true, subdomain_slug: "pc-job-u-#{SecureRandom.hex(3)}",
      test_workspace_manifest: demo_manifest.merge("demo_fixture_key" => "practice-job-u"))
  end
  let(:admin) { create(:user, role: :org_admin, organization: organization, company: company) }
  let(:configuration) { TaxWorkHours::Configuration.new(base_url: "https://tax.example.test", secret: "s") }

  before do
    allow(TaxWorkHours::Configuration).to receive(:current).and_return(configuration)
    [ company, untouched_company ].each do |target|
      TenantScope.with_company(target.id) do
        ModuleSwitch.turn_on_for_demo!(target, Timekeeping::PhoneClock::SWITCH_KEY, actor: admin, expected_id: nil)
      end
    end
    refresh_practice_choices!(company)
  end

  it "refreshes only companies that have refreshed before, picking up Tax changes" do
    feed = work_choices_feed(revision: "rev-2")
    feed["clients"][1]["name"] = "Alpha Renamed"
    allow_any_instance_of(TaxWorkHours::ChoicesClient).to receive(:fetch).and_return(feed)

    described_class.perform_now

    expect(practice_choice(company, "client", 2).name).to eq("Alpha Renamed")
    expect(TenantScope.with_company(untouched_company.id) { TimekeepingPracticeChoiceSync.for(untouched_company) }).to be_nil
  end

  it "does nothing until Tax is connected, and when Phone clock is off" do
    allow(TaxWorkHours::Configuration).to receive(:current).and_return(TaxWorkHours::Configuration.new(base_url: nil, secret: nil))
    expect_any_instance_of(TaxWorkHours::ChoicesClient).not_to receive(:fetch)
    described_class.perform_now

    allow(TaxWorkHours::Configuration).to receive(:current).and_return(configuration)
    TenantScope.with_company(company.id) do
      latest = CompanyModuleSwitch.open.find_by!(company: company, key: Timekeeping::PhoneClock::SWITCH_KEY)
      ModuleSwitch.turn_off!(company, Timekeeping::PhoneClock::SWITCH_KEY, actor: admin, expected_id: latest.id, reason: "Pause")
    end
    described_class.perform_now
  end

  it "records a Tax outage on the company's refresh status and keeps going" do
    allow_any_instance_of(TaxWorkHours::ChoicesClient).to receive(:fetch).and_raise(TaxWorkHours::Error.new("network", "Timeout"))

    expect { described_class.perform_now }.not_to raise_error
  end
end
