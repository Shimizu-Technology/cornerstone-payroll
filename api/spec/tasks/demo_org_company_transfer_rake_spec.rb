# frozen_string_literal: true

require "rails_helper"
require "rake"

# The task prints only ids, counts, fixed values and issue codes. Every
# fixture carries a distinctive synthetic string, and no path may print one.
RSpec.describe "operations:demo_org:transfer_company" do
  let(:sensitive) do
    [ "Zephyrine Quokka Source", "Ostrava Pelican Destination", "Zephyrine Quokka HQ", "Marrowind Bakery Demo",
      "Marigold Ledger Partners", "Marigold Ledger Partners Legal LLC", "INV-QX-77123", "Platform Quill Admin",
      "quill-admin" ]
  end
  let!(:source) { create(:organization, demo: true, name: "Zephyrine Quokka Source", slug: "rake-demo-source") }
  let!(:source_primary) { create_live_demo_company(organization: source, name: "Zephyrine Quokka HQ", fixture_key: "rake-source-hq") }
  let!(:company) { create_live_demo_company(organization: source, name: "Marrowind Bakery Demo", fixture_key: "rake-demo-mover") }
  let!(:destination) { create(:organization, demo: true, name: "Ostrava Pelican Destination", slug: "rake-demo-destination") }
  let!(:super_admin) do
    create(:user, organization: source, company: source_primary, role: :super_admin, name: "Platform Quill Admin",
      email: "quill-admin@example.test")
  end
  let!(:org_admin) { create(:user, organization: source, company: source_primary, role: :org_admin, name: "Source Admin") }
  let!(:invoice) do
    profile = create(:invoice_billing_profile, organization: source, name: "Marigold Ledger Partners",
      legal_name: "Marigold Ledger Partners Legal LLC", is_default: true)
    recipient = create(:invoice_recipient, organization: source, company: nil)
    create(:invoice, :with_line_item, organization: source, company: nil, invoice_recipient: recipient,
      invoice_billing_profile: profile, invoice_number: "INV-QX-77123")
      .tap { |row| row.update_columns(company_id: company.id) }
  end
  let(:base_env) do
    { "COMPANY_ID" => company.id.to_s, "DESTINATION_ORGANIZATION_ID" => destination.id.to_s, "ACTOR_ID" => super_admin.id.to_s,
      "DRY_RUN" => nil, "EXPECTED_SOURCE_ORGANIZATION_ID" => nil }
  end

  before do
    source.update!(primary_company: source_primary)
    Rails.application.load_tasks unless Rake::Task.task_defined?("operations:demo_org:transfer_company")
    Rake::Task["operations:demo_org:transfer_company"].reenable
  end

  # Runs the task and returns [stdout, stderr, exit status].
  def run_task(env)
    saved = env.keys.index_with { |key| ENV[key] }
    env.each { |key, value| ENV[key] = value }
    out = StringIO.new
    err = StringIO.new
    status = 0
    begin
      $stdout = out
      $stderr = err
      Rake::Task["operations:demo_org:transfer_company"].invoke
    rescue SystemExit => e
      status = e.status
    ensure
      $stdout = STDOUT
      $stderr = STDERR
      saved.each { |key, value| ENV[key] = value }
    end
    [ out.string, err.string, status ]
  end

  def expect_no_sensitive_text(*streams)
    text = streams.join("\n")
    sensitive.each { |value| expect(text).not_to include(value) }
  end

  it "previews by default with ids and counts only, and moves nothing" do
    expect(TenantScope.as_system(reason: "Spec") do
      OrganizationCompanyTransfer.new(company: company, destination_organization: destination).preview.to_s
    end).to include("INV-QX-77123", "Marigold Ledger Partners")

    out, err, status = run_task(base_env)

    expect(status).to eq(0)
    expect(err).to be_empty
    summary = JSON.parse(out)
    expect(summary).to include("status" => "ready", "company_id" => company.id, "source_organization_id" => source.id,
      "destination_organization_id" => destination.id, "blocker_codes" => [], "reverse_transfer_possible" => false,
      "warning_codes" => [ "not_reversible" ], "company_invoice_count" => 1)
    expect_no_sensitive_text(out, err)
    expect(company.reload.organization_id).to eq(source.id)
  end

  it "moves the company with DRY_RUN=false and the expected source" do
    out, err, status = run_task(base_env.merge("DRY_RUN" => "false", "EXPECTED_SOURCE_ORGANIZATION_ID" => source.id.to_s))

    expect(status).to eq(0)
    expect(JSON.parse(out)).to include("status" => "transferred", "company_id" => company.id)
    expect_no_sensitive_text(out, err)
    expect(company.reload.organization_id).to eq(destination.id)
  end

  it "exits non-zero with blocker codes when the preview is blocked" do
    destination.update!(status: "inactive")

    out, err, status = run_task(base_env.merge("DRY_RUN" => "false", "EXPECTED_SOURCE_ORGANIZATION_ID" => source.id.to_s))

    expect(status).not_to eq(0)
    expect(JSON.parse(out)).to include("status" => "blocked", "blocker_codes" => [ "destination_not_active_demo" ])
    expect(JSON.parse(err)).to include("status" => "failed", "error" => "blocked")
    expect_no_sensitive_text(out, err)
    expect(company.reload.organization_id).to eq(source.id)
  end

  it "reports a stale source as a conflict code" do
    out, err, status = run_task(base_env.merge("DRY_RUN" => "false", "EXPECTED_SOURCE_ORGANIZATION_ID" => destination.id.to_s))

    expect(status).not_to eq(0)
    expect(out).to be_empty
    expect(JSON.parse(err)).to include("error" => "conflict", "issue_codes" => [ "source_changed" ])
    expect_no_sensitive_text(out, err)
    expect(company.reload.organization_id).to eq(source.id)
  end

  it "refuses an actor who isn't an active super admin" do
    out, err, status = run_task(base_env.merge("ACTOR_ID" => org_admin.id.to_s))

    expect(status).not_to eq(0)
    expect(JSON.parse(err)).to include("error" => "actor_not_active_super_admin")
    expect_no_sensitive_text(out, err)
  end

  it "reports a missing record without echoing input" do
    out, err, status = run_task(base_env.merge("COMPANY_ID" => (Company.maximum(:id) + 1000).to_s))

    expect(status).not_to eq(0)
    expect(JSON.parse(err)).to include("error" => "not_found")
    expect_no_sensitive_text(out, err)
  end

  {
    "COMPANY_ID" => [ "", "12abc", "0", "-3", " 7", "0x10" ],
    "DESTINATION_ORGANIZATION_ID" => [ "1.5" ],
    "ACTOR_ID" => [ "abc" ],
    "DRY_RUN" => [ "False", "no", "" ]
  }.each do |name, values|
    values.each do |value|
      it "refuses #{name}=#{value.inspect}" do
        out, err, status = run_task(base_env.merge(name => value))

        expect(status).not_to eq(0)
        expect(JSON.parse(err)).to include("error" => "invalid_input", "input" => name)
        expect(out).to be_empty
        expect(company.reload.organization_id).to eq(source.id)
      end
    end
  end

  it "requires a strict expected source to apply" do
    [ nil, "", "#{source.id}x" ].each do |value|
      Rake::Task["operations:demo_org:transfer_company"].reenable
      _out, err, status = run_task(base_env.merge("DRY_RUN" => "false", "EXPECTED_SOURCE_ORGANIZATION_ID" => value))

      expect(status).not_to eq(0)
      expect(JSON.parse(err)).to include("error" => "invalid_input", "input" => "EXPECTED_SOURCE_ORGANIZATION_ID")
    end
    expect(company.reload.organization_id).to eq(source.id)
  end

  it "sanitizes unexpected database errors without leaking exception messages" do
    allow_any_instance_of(OrganizationCompanyTransfer)
      .to receive(:preview)
      .and_raise(ActiveRecord::StatementInvalid.new("PG::Error referencing #{invoice.invoice_number} and #{company.name}"))

    out, err, status = run_task(base_env)

    expect(status).not_to eq(0)
    expect(out).to be_empty
    expect(JSON.parse(err)).to eq(
      "task" => "operations:demo_org:transfer_company",
      "status" => "failed",
      "error" => "unexpected_error",
      "error_class" => "ActiveRecord::StatementInvalid"
    )
    expect_no_sensitive_text(out, err)
  end

  it "exits non-zero without leaking the original exception when stderr reporting fails" do
    allow_any_instance_of(OrganizationCompanyTransfer)
      .to receive(:preview)
      .and_raise(ActiveRecord::StatementInvalid.new("PG::Error referencing #{invoice.invoice_number} and #{company.name}"))
    allow(DemoOrgCompanyTransferTask).to receive(:warn).and_raise(IOError, "stderr write failed")

    out, err, status = run_task(base_env)

    expect(status).to eq(1)
    expect(out).to be_empty
    expect(err).to be_empty
    expect_no_sensitive_text(out, err)
  end
end
