# frozen_string_literal: true

require "rails_helper"
require "rake"

RSpec.describe "operations:tax_cutover:preflight" do
  let(:task) { Rake::Task["operations:tax_cutover:preflight"] }
  let(:organization) { create(:organization, name: "Preflight Rake Firm Sensitive") }
  let(:company) { create(:company, organization: organization, name: "Preflight Rake Practice Sensitive") }
  let(:env_keys) { %w[ORGANIZATION_ID PRACTICE_COMPANY_ID MODE ALLOW_DEMO TAX_STAFF_AUTH_SHARED_SECRET] }

  before(:all) do
    Rails.application.load_tasks unless Rake::Task.task_defined?("operations:tax_cutover:preflight")
  end

  around do |example|
    saved = env_keys.index_with { |key| ENV.fetch(key, nil) }
    env_keys.each { |key| ENV.delete(key) }
    example.run
  ensure
    saved.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
  end

  before { task.reenable }

  # [parsed stdout, whether the task aborted]
  def run_task
    buffer = StringIO.new
    original = $stdout
    $stdout = buffer
    aborted = false
    begin
      task.invoke
    rescue SystemExit
      aborted = true
    ensure
      $stdout = original
    end
    [ JSON.parse(buffer.string), aborted ]
  end

  it "exits non-zero with only a reason code when ORGANIZATION_ID or PRACTICE_COMPANY_ID is missing or non-numeric" do
    expect(run_task).to eq([ { "ok" => false, "error" => "invalid_organization_id" }, true ])

    task.reenable
    ENV["ORGANIZATION_ID"] = organization.id.to_s
    ENV["PRACTICE_COMPANY_ID"] = "12; DROP"
    expect(run_task).to eq([ { "ok" => false, "error" => "invalid_practice_company_id" }, true ])

    task.reenable
    ENV["PRACTICE_COMPANY_ID"] = company.id.to_s
    ENV["MODE"] = ""
    expect(run_task).to eq([ { "ok" => false, "error" => "invalid_mode" }, true ])

    task.reenable
    ENV.delete("MODE")
    ENV["ALLOW_DEMO"] = "yes"
    expect(run_task).to eq([ { "ok" => false, "error" => "invalid_allow_demo" }, true ])
  end

  it "exits non-zero for a demo organization unless ALLOW_DEMO=1" do
    demo = create(:organization, demo: true)
    ENV["ORGANIZATION_ID"] = demo.id.to_s
    ENV["PRACTICE_COMPANY_ID"] = create(:company, organization: demo).id.to_s
    expect(run_task).to eq([ { "ok" => false, "error" => "demo_organization_refused" }, true ])

    task.reenable
    ENV["ALLOW_DEMO"] = "1"
    payload, aborted = run_task
    expect(aborted).to be(false)
    expect(payload).to include("mode" => "pre_cutover", "organization_id" => demo.id)
  end

  it "prints the sanitized readiness report and exits zero even when blockers remain" do
    ENV["ORGANIZATION_ID"] = organization.id.to_s
    ENV["PRACTICE_COMPANY_ID"] = company.id.to_s
    ENV["MODE"] = "post_cutover_retirement"
    ENV["TAX_STAFF_AUTH_SHARED_SECRET"] = "rake-legacy-secret-value"

    payload, aborted = run_task

    expect(aborted).to be(false)
    expect(payload).to include("ok" => false, "mode" => "post_cutover_retirement", "organization_id" => organization.id,
      "practice_company_id" => company.id)
    expect(payload["blockers"]).to include("native_master_on", "legacy_env_retired")
    legacy = payload["checks"].find { |entry| entry["key"] == "legacy_env_retired" }
    expect(legacy.dig("present", "TAX_STAFF_AUTH_SHARED_SECRET")).to be(true)
    text = payload.to_json
    [ "rake-legacy-secret-value", organization.name, company.name ].each { |value| expect(text).not_to include(value) }
  end
end
