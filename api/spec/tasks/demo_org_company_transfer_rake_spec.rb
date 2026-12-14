# frozen_string_literal: true

require "rails_helper"
require "rake"

RSpec.describe "operations:demo_org:transfer_company" do
  let!(:source) { create(:organization, demo: true, name: "Rake Demo Source", slug: "rake-demo-source") }
  let!(:source_primary) { create_live_demo_company(organization: source, name: "Rake Source HQ", fixture_key: "rake-source-hq") }
  let!(:company) { create_live_demo_company(organization: source, name: "Rake Demo Mover", fixture_key: "rake-demo-mover") }
  let!(:destination) { create(:organization, demo: true, name: "Rake Demo Destination", slug: "rake-demo-destination") }
  let!(:super_admin) { create(:user, organization: source, company: source_primary, role: :super_admin, name: "Platform Admin") }
  let!(:org_admin) { create(:user, organization: source, company: source_primary, role: :org_admin, name: "Source Admin") }

  before do
    source.update!(primary_company: source_primary)
    Rails.application.load_tasks unless Rake::Task.task_defined?("operations:demo_org:transfer_company")
    Rake::Task["operations:demo_org:transfer_company"].reenable
  end

  def run_task(env)
    saved = env.keys.index_with { |key| ENV[key.to_s] }
    env.each { |key, value| ENV[key.to_s] = value }
    Rake::Task["operations:demo_org:transfer_company"].invoke
  ensure
    saved.each { |key, value| ENV[key.to_s] = value }
  end

  let(:base_env) do
    { COMPANY_ID: company.id.to_s, DESTINATION_ORGANIZATION_ID: destination.id.to_s, ACTOR_ID: super_admin.id.to_s,
      DRY_RUN: nil, EXPECTED_SOURCE_ORGANIZATION_ID: nil }
  end

  it "previews by default and moves nothing" do
    expect { run_task(base_env) }.to output(/"destination_mode": "existing_demo_organization".*mode=dry_run.*blockers=0/m).to_stdout
    expect(company.reload.organization_id).to eq(source.id)
  end

  it "moves the company with DRY_RUN=false and the expected source" do
    expect { run_task(base_env.merge(DRY_RUN: "false", EXPECTED_SOURCE_ORGANIZATION_ID: source.id.to_s)) }
      .to output(/mode=applied company_id=#{company.id} destination_organization_id=#{destination.id}/).to_stdout
    expect(company.reload.organization_id).to eq(destination.id)
  end

  it "refuses an actor who isn't a super admin" do
    expect { run_task(base_env.merge(ACTOR_ID: org_admin.id.to_s)) }
      .to raise_error(SystemExit).and output(/must be an active super admin/).to_stderr
  end

  it "refuses to apply without the expected source" do
    expect { run_task(base_env.merge(DRY_RUN: "false")) }
      .to raise_error(SystemExit).and output(/FAIL.*EXPECTED_SOURCE_ORGANIZATION_ID/).to_stderr.and output(/"blockers": \[\]/).to_stdout
    expect(company.reload.organization_id).to eq(source.id)
  end
end
