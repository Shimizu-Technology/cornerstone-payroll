# frozen_string_literal: true

require "rails_helper"

# p2.04 (#971): catalog names reach the primary company's timekeeping work
# categories only for a demo organization (until the native timekeeping
# switchover), never client data, and hand-made categories are left alone.
RSpec.describe TaxServiceCatalogSyncJob, type: :job do
  let(:demo) { create(:organization, demo: true) }
  let(:company) { create(:company, organization: demo) }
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
end
