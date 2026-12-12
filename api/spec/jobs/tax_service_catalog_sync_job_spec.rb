# frozen_string_literal: true

require "rails_helper"

# p2.04 (#971): catalog names reach the primary company's timekeeping work
# categories only for a demo organization (until the native timekeeping
# switchover), never client data, and hand-made categories are left alone.
RSpec.describe TaxServiceCatalogSyncJob, type: :job do
  let(:demo) { create(:organization, demo: true) }
  # A demo organization's companies are demo companies, like Harbor Finch's.
  let(:company) { create_live_demo_company(organization: demo) }
  let(:actor) { create(:user, organization: demo, company: company, role: :org_admin) }

  before do
    RlsDatabase.reset_isolated_runtime_cache!
    demo.update!(primary_company: company)
  end

  after { RlsDatabase.reset_isolated_runtime_cache! }

  def categories(company_id = company.id)
    TenantScope.with_company(company_id) do
      TimekeepingWorkCategory.where(company_id: company_id).order(:id).pluck(:code, :name, :status)
    end
  end

  def catalog!(organization = demo)
    as_tax_staff(organization) do
      type = PracticeServiceType.create!(organization: organization, name: "Individual returns")
      task = type.tasks.create!(organization: organization, name: "Prepare")
      TaxClient.create!(organization: organization, first_name: "Never", last_name: "Synced", email: "never@example.test")
      [ type, task ]
    end
  end

  it "creates, renames, archives and reactivates synced categories on a demo organization, leaving hand-made ones" do
    type, task = catalog!
    TenantScope.with_company(company.id) do
      TimekeepingWorkCategory.create!(company: company, name: "Office admin", created_by_user: actor)
    end

    described_class.perform_now(demo.id, actor.id)
    expect(categories).to contain_exactly(
      [ nil, "Office admin", "active" ],
      [ "TAXSVC-#{type.id}", "Individual returns", "active" ],
      [ "TAXTASK-#{task.id}", "Individual returns: Prepare", "active" ]
    )
    expect(categories.flatten.compact.join(" ")).not_to include("Never", "never@example.test")

    as_tax_staff(demo) do
      type.update!(name: "Personal returns")
      task.update!(is_active: false)
    end
    described_class.perform_now(demo.id, actor.id)
    expect(categories).to contain_exactly(
      [ nil, "Office admin", "active" ],
      [ "TAXSVC-#{type.id}", "Personal returns", "active" ],
      [ "TAXTASK-#{task.id}", "Individual returns: Prepare", "archived" ]
    )

    as_tax_staff(demo) { task.update!(is_active: true) }
    described_class.perform_now(demo.id, actor.id)
    expect(categories).to include([ "TAXTASK-#{task.id}", "Personal returns: Prepare", "active" ])
    expect(categories.size).to eq(3)

    system_entries = TenantScope.as_tax_system(reason: "Read spec Tax audit entries", actor: "spec") do
      TaxAuditLog.where(action: "tax_service_catalog_sync").pluck(:organization_id, :actor_label)
    end
    expect(system_entries).to all(eq([ demo.id, "TaxServiceCatalogSyncJob" ]))
  end

  it "skips a desired name that a hand-made category already uses" do
    type, = catalog!
    TenantScope.with_company(company.id) do
      TimekeepingWorkCategory.create!(company: company, name: "Individual returns", created_by_user: actor)
    end

    described_class.perform_now(demo.id, actor.id)

    expect(categories.map(&:first)).not_to include("TAXSVC-#{type.id}")
    expect(categories.size).to eq(2)
  end

  it "lets a demo organization use a demo company as its primary company, and a live organization only a live one" do
    expect(company.demo?).to be(true)
    expect(demo.reload.primary_company_id).to eq(company.id)

    live = create(:organization)
    live_demo_company = create_live_demo_company(organization: live, fixture_key: "live-org-demo")
    expect(live.update(primary_company: live_demo_company)).to be(false)
    expect(live.errors[:primary_company]).to include("must be a live client")
  end

  it "skips the sync when the primary company is no longer in the organization" do
    catalog!
    other_org = create(:organization)
    stray = create(:company, organization: other_org)
    demo.update_column(:primary_company_id, stray.id)

    described_class.perform_now(demo.id, actor.id)

    expect(categories(stray.id)).to be_empty
    expect(categories).to be_empty
  end

  it "adopts a hand-typed lowercase synced code instead of failing on it, and strips truncated names" do
    type, task = as_tax_staff(demo) do
      type = PracticeServiceType.create!(organization: demo, name: "A" * 118)
      [ type, type.tasks.create!(organization: demo, name: "Review") ]
    end
    TenantScope.with_company(company.id) do
      TimekeepingWorkCategory.create!(company: company, name: "Old name", code: "taxsvc-#{type.id}", created_by_user: actor)
    end

    described_class.perform_now(demo.id, actor.id)
    described_class.perform_now(demo.id, actor.id)

    expect(categories).to contain_exactly(
      [ "taxsvc-#{type.id}", "A" * 118, "active" ],
      [ "TAXTASK-#{task.id}", "#{'A' * 118}:", "active" ]
    )
  end

  it "does nothing for a live organization" do
    live = create(:organization)
    live_company = create(:company, organization: live)
    live.update!(primary_company: live_company)
    live_actor = create(:user, organization: live, company: live_company, role: :org_admin)
    catalog!(live)

    expect(TaxServiceCatalogSync.enabled_for?(live)).to be(false)
    expect(TaxServiceCatalogSync.enqueue(live, actor: live_actor)).to be(false)
    described_class.perform_now(live.id, live_actor.id)

    expect(categories(live_company.id)).to be_empty
  end

  it "fails closed when the isolated Tax runtime isn't verified" do
    catalog!
    allow(RlsDatabase).to receive(:verify_isolated_runtime!).and_raise(RlsDatabase::IsolatedRuntimeNotReadyError, "not ready")

    expect { described_class.perform_now(demo.id, actor.id) }.to raise_error(RlsDatabase::IsolatedRuntimeNotReadyError)
    expect(categories).to be_empty
  end

  it "queues nothing while a historical import suppresses the sync, even for an organization it would sync" do
    expect(TaxServiceCatalogSync.enabled_for?(demo)).to be(true)

    expect do
      TaxServiceCatalogSync.suppressed do
        expect(TaxServiceCatalogSync.enqueue(demo, actor: actor)).to be(false)
      end
    end.not_to have_enqueued_job(described_class)
    expect(TaxServiceCatalogSync.suppressed?).to be(false)
    expect { TaxServiceCatalogSync.enqueue(demo, actor: actor) }.to have_enqueued_job(described_class).with(demo.id, actor.id)
  end
end
