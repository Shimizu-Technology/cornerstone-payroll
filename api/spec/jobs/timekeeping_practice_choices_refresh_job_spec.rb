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

  describe "which companies it refreshes" do
    let(:other_organization) { create(:organization) }
    let(:second_practice) { demo_company_for(other_organization, "pc-job-second") }

    def seed_ledger!(target)
      TenantScope.with_company(target.id) do
        TimekeepingPracticeChoiceSync.create!(company: target, status: "succeeded", catalog_revision: "stale", last_attempted_at: 1.day.ago,
                                              last_succeeded_at: 1.day.ago)
      end
    end

    it "skips a company that has Phone clock on and a ledger but isn't its organization's practice company" do
      # untouched_company is company's sibling: Phone clock on, a ledger from before, never designated.
      seed_ledger!(untouched_company)
      fetches = 0
      allow_any_instance_of(TaxWorkHours::ChoicesClient).to receive(:fetch) do
        fetches += 1
        work_choices_feed(revision: "rev-2")
      end

      described_class.perform_now

      expect(fetches).to eq(1)
      expect(practice_choice(company, "client", 2).last_seen_revision).to eq("rev-2")
      TenantScope.with_company(untouched_company.id) do
        expect(TimekeepingPracticeChoice.where(company_id: untouched_company.id)).to be_empty
        expect(TimekeepingPracticeChoiceSync.for(untouched_company)).to have_attributes(catalog_revision: "stale")
      end
    end

    it "asks Tax once for every practice company, with no tenant scope or open transaction, and applies that answer to each" do
      refresh_practice_choices!(second_practice)
      baseline = ActiveRecord::Base.connection.open_transactions
      during_fetch = []
      allow_any_instance_of(TaxWorkHours::ChoicesClient).to receive(:fetch) do
        during_fetch << [ TenantScope.current, ActiveRecord::Base.connection.open_transactions ]
        work_choices_feed(revision: "rev-2")
      end

      described_class.perform_now

      expect(during_fetch).to eq([ [ nil, baseline ] ])
      expect(practice_choice(company, "client", 2).last_seen_revision).to eq("rev-2")
      expect(practice_choice(second_practice, "client", 2).last_seen_revision).to eq("rev-2")
    end

    it "records one Tax outage on every practice company's status" do
      refresh_practice_choices!(second_practice)
      allow_any_instance_of(TaxWorkHours::ChoicesClient).to receive(:fetch).and_raise(TaxWorkHours::Error.new("network", "Timeout", subject: :choices))

      described_class.perform_now

      [ company, second_practice ].each do |target|
        status = TenantScope.with_company(target.id) { TimekeepingPracticeChoiceSync.for(target) }
        expect(status).to have_attributes(status: "failed", last_error_code: "network", catalog_revision: "rev-1")
        expect(status.last_error_message).to include("client and task choices").or include("reach Cornerstone Tax")
      end
    end

    it "keeps going when one company can no longer be refreshed" do
      refresh_practice_choices!(second_practice)
      allow_any_instance_of(TaxWorkHours::ChoicesClient).to receive(:fetch).and_return(work_choices_feed(revision: "rev-2"))
      admin2 = create(:user, role: :org_admin, organization: other_organization, company: second_practice)
      TenantScope.with_company(second_practice.id) do
        latest = CompanyModuleSwitch.open.find_by!(company: second_practice, key: Timekeeping::PhoneClock::SWITCH_KEY)
        ModuleSwitch.turn_off!(second_practice, Timekeeping::PhoneClock::SWITCH_KEY, actor: admin2, expected_id: latest.id, reason: "Pause")
      end

      expect { described_class.perform_now }.not_to raise_error

      expect(practice_choice(company, "client", 2).last_seen_revision).to eq("rev-2")
      expect(practice_choice(second_practice, "client", 2).last_seen_revision).to eq("rev-1")
    end

    it "does its own per-company scoping rather than running under one scope for the whole job" do
      expect(described_class.rls_mode).to be_nil
    end
  end
end
