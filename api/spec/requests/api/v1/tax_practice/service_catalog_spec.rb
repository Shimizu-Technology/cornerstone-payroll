# frozen_string_literal: true

require "rails_helper"

# p2.04 (#971): the practice service catalog is Tax-admin only, assignments
# are admin-only writes, and the timekeeping work category sync is queued
# only for a demo organization while the legacy Tax app is the master.
RSpec.describe "Api::V1::TaxPractice service catalog", type: :request do
  include ActiveJob::TestHelper

  let(:organization) { create(:organization) }
  let(:company) { create(:company, organization: organization) }
  let(:preparer) { create(:user, organization: organization, company: nil, role: :tax_only, clerk_id: "user_sc_preparer") }
  let(:tax_admin) { create(:user, organization: organization, company: company, role: :org_admin, clerk_id: "user_sc_admin") }
  let(:types_path) { "/api/v1/tax_practice/service_types" }

  around do |example|
    original = ENV.fetch("REQUIRE_MFA", nil)
    ENV["REQUIRE_MFA"] = "false"
    example.run
  ensure
    original.nil? ? ENV.delete("REQUIRE_MFA") : ENV["REQUIRE_MFA"] = original
  end

  before do
    RlsDatabase.reset_isolated_runtime_cache!
    organization.update!(primary_company: company)
    tax_workspace_on!(organization)
    tax_grant!(preparer, organization)
    tax_grant!(tax_admin, organization, tax_role: "admin")
  end

  after { RlsDatabase.reset_isolated_runtime_cache! }

  def sync_jobs
    enqueued_jobs.select { |job| job["job_class"] == "TaxServiceCatalogSyncJob" }
  end

  it "refuses non-admin Tax staff on every catalog route and logs the denials" do
    type = as_tax_staff(organization) { PracticeServiceType.create!(organization: organization, name: "Individual returns") }
    headers = tax_sign_in(preparer)

    get types_path, headers: headers
    expect(response).to have_http_status(:forbidden)
    post types_path, headers: headers, as: :json, params: { service_type: { name: "Bookkeeping" } }
    expect(response).to have_http_status(:forbidden)
    patch "#{types_path}/#{type.id}", headers: headers, as: :json, params: { service_type: { name: "Renamed" } }
    expect(response).to have_http_status(:forbidden)
    post "#{types_path}/#{type.id}/tasks", headers: headers, as: :json, params: { task: { name: "Prepare" } }
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body).to include("code" => "tax_admin_required")
    expect(tax_audit_entries.last(4).map(&:outcome)).to all(eq("denied"))
    expect(as_tax_staff(organization) { type.reload.name }).to eq("Individual returns")
  end

  it "lets a Tax admin manage service types and tasks, and queues no sync for a live organization" do
    headers = tax_sign_in(tax_admin)

    post types_path, headers: headers, as: :json,
      params: { service_type: { name: "Individual returns", color: "#3366FF", position: 1 } }
    expect(response).to have_http_status(:created), response.body
    type_id = response.parsed_body.dig("service_type", "id")
    post types_path, headers: headers, as: :json, params: { service_type: { name: "individual RETURNS" } }
    expect(response).to have_http_status(:unprocessable_content)

    post "#{types_path}/#{type_id}/tasks", headers: headers, as: :json, params: { task: { name: "Prepare return" } }
    expect(response).to have_http_status(:created), response.body
    task_id = response.parsed_body.dig("task", "id")
    patch "#{types_path}/#{type_id}/tasks/#{task_id}", headers: headers, as: :json, params: { task: { position: 3 } }
    expect(response).to have_http_status(:ok)

    get types_path, headers: headers
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to include("work_category_sync" => false)
    expect(response.parsed_body.fetch("service_types").first).to include("name" => "Individual returns",
      "tasks" => [ include("name" => "Prepare return", "position" => 3) ])

    patch "#{types_path}/#{type_id}", headers: headers, as: :json, params: { service_type: { is_active: false } }
    expect(response.parsed_body.dig("service_type", "is_active")).to be(false)
    delete "#{types_path}/#{type_id}/tasks/#{task_id}", headers: headers
    expect(response).to have_http_status(:no_content)

    expect(sync_jobs).to be_empty
    expect(tax_audit_entries.select { |entry| entry.event_category == "mutation" }.size).to eq(5)
    expect(payroll_audit_actions.grep(/tax_practice/)).to be_empty
    TenantScope.with_company(company.id) { expect(TimekeepingWorkCategory.where(company_id: company.id)).to be_empty }
  end

  it "queues the work category sync after each catalog change on a demo organization" do
    demo = create(:organization, demo: true)
    demo_company = create(:company, organization: demo)
    demo.update!(primary_company: demo_company)
    demo_admin = create(:user, organization: demo, company: demo_company, role: :org_admin, clerk_id: "user_sc_demo_admin")
    tax_workspace_on!(demo)
    tax_grant!(demo_admin, demo, tax_role: "admin")
    headers = tax_sign_in(demo_admin)

    post types_path, headers: headers, as: :json, params: { service_type: { name: "Bookkeeping" } }
    expect(response).to have_http_status(:created), response.body
    type_id = response.parsed_body.dig("service_type", "id")
    post "#{types_path}/#{type_id}/tasks", headers: headers, as: :json, params: { task: { name: "Reconcile" } }

    expect(sync_jobs.size).to eq(2)
    expect(sync_jobs.last["arguments"]).to eq([ demo.id, demo_admin.id ])
    get types_path, headers: headers
    expect(response.parsed_body).to include("work_category_sync" => true)
  end

  it "refuses assigning an inactive service type and treats a concurrent duplicate assignment as already assigned" do
    client = as_tax_staff(organization) { TaxClient.create!(organization: organization, first_name: "Ira", last_name: "Sample") }
    inactive = as_tax_staff(organization) do
      PracticeServiceType.create!(organization: organization, name: "Retired service", is_active: false)
    end
    active = as_tax_staff(organization) { PracticeServiceType.create!(organization: organization, name: "Current service") }
    path = "/api/v1/tax_practice/clients/#{client.id}/service_types"

    post path, headers: tax_sign_in(tax_admin), as: :json, params: { practice_service_type_id: inactive.id }
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body).to include("code" => "service_type_inactive")

    # Another request assigns the type between this request's check and its insert.
    as_tax_staff(organization) do
      TaxClientServiceType.create!(organization: organization, tax_client: client, practice_service_type: active)
    end
    raced = false
    allow_any_instance_of(ActiveRecord::Associations::CollectionProxy).to receive(:find_by).and_wrap_original do |original, *args, **kwargs|
      criteria = args.first.is_a?(Hash) ? args.first : kwargs
      if !raced && criteria.symbolize_keys == { practice_service_type_id: active.id }
        raced = true
        next nil
      end
      original.call(*args, **kwargs)
    end
    post path, headers: tax_sign_in(tax_admin), as: :json, params: { practice_service_type_id: active.id }
    expect(response).to have_http_status(:ok), response.body
    expect(as_tax_staff(organization) { client.client_service_types.count }).to eq(1)
    expect(tax_audit_entries.last.metadata).to include("already_assigned" => true)
  end

  it "lets every Tax role list a client's service types but only Tax admins assign or remove them" do
    client = as_tax_staff(organization) { TaxClient.create!(organization: organization, first_name: "Sam", last_name: "Sample") }
    type = as_tax_staff(organization) { PracticeServiceType.create!(organization: organization, name: "Payroll filings") }
    other_org = create(:organization)
    foreign_type = as_tax_staff(other_org) { PracticeServiceType.create!(organization: other_org, name: "Payroll filings") }
    path = "/api/v1/tax_practice/clients/#{client.id}/service_types"

    post path, headers: tax_sign_in(preparer), as: :json, params: { practice_service_type_id: type.id }
    expect(response).to have_http_status(:forbidden)

    post path, headers: tax_sign_in(tax_admin), as: :json, params: { practice_service_type_id: foreign_type.id }
    expect(response).to have_http_status(:not_found)
    post path, headers: tax_sign_in(tax_admin), as: :json, params: { practice_service_type_id: type.id }
    expect(response).to have_http_status(:created), response.body
    post path, headers: tax_sign_in(tax_admin), as: :json, params: { practice_service_type_id: type.id }
    expect(response).to have_http_status(:ok)
    expect(tax_audit_entries.last).to have_attributes(event_category: "read", outcome: "success",
      resource_type: "TaxClientServiceType", tax_client_id: client.id)
    expect(tax_audit_entries.last.metadata).to include("already_assigned" => true)

    get path, headers: tax_sign_in(preparer)
    expect(response.parsed_body.fetch("service_types").pluck("name")).to eq([ "Payroll filings" ])
    get "/api/v1/tax_practice/clients/#{client.id}", headers: tax_sign_in(preparer)
    expect(response.parsed_body.dig("client", "service_types").pluck("id")).to eq([ type.id ])

    delete "#{path}/#{type.id}", headers: tax_sign_in(preparer)
    expect(response).to have_http_status(:forbidden)
    delete "#{path}/#{type.id}", headers: tax_sign_in(tax_admin)
    expect(response).to have_http_status(:no_content)
    expect(as_tax_staff(organization) { client.client_service_types.count }).to eq(0)
  end
end
