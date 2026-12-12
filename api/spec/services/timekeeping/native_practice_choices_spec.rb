# frozen_string_literal: true

require "rails_helper"

# p4.05 (#997): once an organization's Tax Practice timekeeping master is on,
# its practice company's client, category and task choices come from its own
# Tax Practice records, never from Cornerstone Tax's feed.
RSpec.describe "Timekeeping native practice choices" do
  include PracticeChoicesHelpers
  include TaxPracticeRequestHelpers
  include ActiveJob::TestHelper

  let(:organization) { create(:organization) }
  let(:practice) { demo_company_for(organization, "p405-practice") }
  let(:other) { demo_company_for(organization, "p405-other") }
  let(:admin) { create(:user, role: :org_admin, organization: organization, company: practice) }
  let(:native_source) { TaxPracticeNativeMaster::CHOICE_SOURCE }

  before do
    RlsDatabase.reset_isolated_runtime_cache!
    designate_practice_company!(practice)
    enable_phone_clock!(practice)
  end

  after { RlsDatabase.reset_isolated_runtime_cache! }

  def catalog!
    as_tax_staff(organization) do
      internal, = TaxClient.find_or_create_internal(organization)
      alpha = TaxClient.create!(organization: organization, client_type: "business", business_name: "Alpha Native Co")
      old = TaxClient.create!(organization: organization, first_name: "Former", last_name: "Client")
      old.archive!(admin)
      type = PracticeServiceType.create!(organization: organization, name: "Bookkeeping", position: 1)
      task = type.tasks.create!(organization: organization, name: "Bank reconciliation")
      retired_type = PracticeServiceType.create!(organization: organization, name: "Payroll filings", position: 2, is_active: false)
      orphan_task = retired_type.tasks.create!(organization: organization, name: "Quarterly returns")
      { internal: internal, alpha: alpha, old: old, type: type, task: task, retired_type: retired_type, orphan_task: orphan_task }
    end
  end

  def choices(company = practice, source: native_source)
    TenantScope.with_company(company.id) do
      TimekeepingPracticeChoice.where(company_id: company.id, source_instance: source).order(:kind, :source_id)
        .pluck(:kind, :source_id, :name, :status, :parent_source_id)
    end
  end

  def native_sync!
    TimekeepingNativePracticeChoicesSyncJob.perform_now(organization.id)
  end

  def select!(company = practice, **picks)
    TenantScope.with_company(company.id) do
      TimekeepingPracticeChoice.transaction { Timekeeping::PracticeChoices.validate_selection!(company: company, **picks) }
    end
  end

  def choice_row(kind, record, source: native_source)
    TenantScope.with_company(practice.id) do
      TimekeepingPracticeChoice.find_by!(company_id: practice.id, source_instance: source, kind: kind, source_id: record.is_a?(Integer) ? record : record.id)
    end
  end

  it "does nothing while the switch is off" do
    catalog!
    expect(TimekeepingNativePracticeChoicesSyncJob.enqueue(organization)).to be(false)
    native_sync!

    expect(choices).to be_empty
    expect(TenantScope.with_company(practice.id) { Timekeeping::PracticeChoices.source_for(practice) }).to eq(Timekeeping::PracticeChoices::SOURCE)
  end

  it "mirrors Tax Practice clients, service types and tasks with their status, and only to the practice company" do
    records = catalog!
    native_clock_master_on!(organization)
    native_sync!

    expect(choices).to contain_exactly(
      [ "category", records[:type].id, "Bookkeeping", "active", nil ],
      [ "category", records[:retired_type].id, "Payroll filings", "archived", nil ],
      [ "client", records[:internal].id, records[:internal].display_name, "active", nil ],
      [ "client", records[:alpha].id, "Alpha Native Co", "active", nil ],
      [ "client", records[:old].id, "Client, Former", "archived", nil ],
      [ "task", records[:task].id, "Bank reconciliation", "active", records[:type].id ],
      [ "task", records[:orphan_task].id, "Quarterly returns", "archived", records[:retired_type].id ]
    )
    expect(choices(other)).to be_empty
    ledger = TenantScope.with_company(practice.id) { TimekeepingPracticeChoiceSync.for(practice, source_instance: native_source) }
    expect(ledger).to have_attributes(status: "succeeded")
    expect(ledger.catalog_revision).to start_with("native-")

    payload = TenantScope.with_company(practice.id) { Timekeeping::PracticeChoices.staff_payload(company: practice) }
    expect(payload["clients"].pluck("name")).to contain_exactly(records[:internal].display_name, "Alpha Native Co")
    expect(payload["categories"].pluck("name")).to eq([ "Bookkeeping" ])
    expect(payload["tasks"].pluck("name")).to eq([ "Bank reconciliation" ])
    admin_view = TenantScope.with_company(practice.id) { Timekeeping::PracticeChoices.admin_payload(company: practice) }
    expect(admin_view["master"]["name"]).to eq("Tax Practice")

    audit = TenantScope.as_tax_system(reason: "Read spec Tax audit entries", actor: "spec") do
      TaxAuditLog.where(action: Timekeeping::PracticeChoices::NativeFeed::ACTION).pluck(:organization_id)
    end
    expect(audit).to eq([ organization.id ])
  end

  it "propagates renames, archives and unarchives, and leaves an unchanged catalog alone" do
    records = catalog!
    native_clock_master_on!(organization)
    native_sync!
    alpha_choice = choice_row("client", records[:alpha])

    as_tax_staff(organization) do
      records[:alpha].archive!(admin)
      records[:old].unarchive!
      records[:type].update!(name: "Monthly bookkeeping")
    end
    native_sync!

    expect(choice_row("client", records[:alpha])).to have_attributes(id: alpha_choice.id, status: "archived")
    expect(choice_row("client", records[:old]).status).to eq("active")
    expect(choice_row("category", records[:type]).name).to eq("Monthly bookkeeping")
    expect { native_sync! }.not_to(change { choices })
    revision = TenantScope.with_company(practice.id) { TimekeepingPracticeChoiceSync.for(practice, source_instance: native_source).counts }
    expect(revision).to include("clients" => 3, "categories" => 2, "tasks" => 2)
  end

  it "never lets Cornerstone Tax's feed write over a switched-over company, and refuses a company that isn't the practice company" do
    refresh_practice_choices!(practice) # mirrored from Cornerstone Tax before the switchover
    catalog!
    native_clock_master_on!(organization)

    expect { refresh_practice_choices!(practice, work_choices_feed(revision: "rev-2"), designate: false) }
      .to raise_error(Timekeeping::PracticeChoices::SourceChanged)
    expect(TenantScope.with_company(practice.id) { TimekeepingPracticeChoiceSync.for(practice).catalog_revision }).to eq("rev-1")

    enable_phone_clock!(other)
    expect do
      TenantScope.with_company(other.id) do
        Timekeeping::PracticeChoices::Sync.new(company: other, source: native_source, client: feed_client(work_choices_feed)).call
      end
    end.to raise_error(Timekeeping::PracticeChoices::NotPracticeCompany)
    expect(choices(other)).to be_empty
  end

  it "accepts only Tax Practice choices for new time once switched over, keeping a Cornerstone Tax choice only where it was already recorded" do
    refresh_practice_choices!(practice)
    records = catalog!
    native_clock_master_on!(organization)
    native_sync!
    legacy_client = choice_row("client", 2, source: Timekeeping::PracticeChoices::SOURCE)
    legacy_category = choice_row("category", 10, source: Timekeeping::PracticeChoices::SOURCE)

    expect { select!(client_id: legacy_client.id, category_id: legacy_category.id) }.to raise_error(Timekeeping::PracticeChoices::ConflictError) do |error|
      expect(error.code).to eq("work_choice_retired")
    end
    kept = select!(client_id: legacy_client.id, category_id: legacy_category.id, retired_ok_ids: [ legacy_client.id, legacy_category.id ])
    expect(kept.client).to eq(legacy_client)

    internal = choice_row("client", records[:internal])
    category = choice_row("category", records[:type])
    task = choice_row("task", records[:task])
    selection = select!(client_id: internal.id, category_id: category.id, task_id: task.id)
    expect(selection).to have_attributes(client: internal, category: category, task: task)
    expect(selection.catalog_revision).to start_with("native-")

    archived = choice_row("client", records[:old])
    expect { select!(client_id: archived.id) }.to raise_error(Timekeeping::PracticeChoices::ConflictError)
  end

  it "refreshes a switched-over practice company on the schedule from Tax Practice, without Cornerstone Tax" do
    records = catalog!
    native_clock_master_on!(organization)
    native_sync!
    as_tax_staff(organization) { TaxClient.create!(organization: organization, client_type: "business", business_name: "Later Native Co") }
    allow(TaxWorkHours::Configuration).to receive(:current).and_return(TaxWorkHours::Configuration.new(base_url: nil, secret: nil))
    allow(TaxWorkHours::ChoicesClient).to receive(:new).and_raise("Cornerstone Tax must not be asked")

    TimekeepingPracticeChoicesRefreshJob.perform_now

    expect(choices.map { |row| row[2] }).to include("Later Native Co", records[:alpha].business_name)
  end

  it "queues a refresh after a catalog or client change commits once switched over, never inside a historical import" do
    catalog!
    expect { TaxServiceCatalogSync.enqueue(organization, actor: admin) }.not_to have_enqueued_job(TimekeepingNativePracticeChoicesSyncJob)

    native_clock_master_on!(organization)
    expect(TaxServiceCatalogSync.native_timekeeping_master?(organization)).to be(true)
    expect(TaxServiceCatalogSync.enabled_for?(organization)).to be(true)
    expect { TaxServiceCatalogSync.enqueue(organization, actor: admin) }
      .to have_enqueued_job(TimekeepingNativePracticeChoicesSyncJob).with(organization.id)
    expect do
      TaxServiceCatalogSync.suppressed do
        expect(TimekeepingNativePracticeChoicesSyncJob.enqueue(organization)).to be(false)
      end
    end.not_to have_enqueued_job(TimekeepingNativePracticeChoicesSyncJob)
  end
end
