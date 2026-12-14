# frozen_string_literal: true

require "rails_helper"
require "rake"

RSpec.describe "workforce_history rake tasks" do
  include ExternalWorkforceHistoryHelpers

  let(:company) { aire_demo_company(name: "Harbor Finch Kitchen") }
  let(:admin) { create(:user, role: :org_admin, organization: company.organization, company: company) }
  let(:accountant) { create(:user, role: :accountant, organization: company.organization, company: company) }
  let(:bundle_dir) { Dir.mktmpdir("ewh-rake") }
  let(:env_keys) { %w[COMPANY_ID EXPECTED_COMPANY_NAME BUNDLE_DIR ACTOR_USER_ID APPLY SNAPSHOT_KEY RECORD_TYPE SOURCE_ID] }

  before do
    Rails.application.load_tasks unless Rake::Task.task_defined?("workforce_history:import_snapshot")
    Rake::Task["workforce_history:import_snapshot"].reenable
    Rake::Task["workforce_history:verify_snapshot"].reenable
    enable_phone_clock_for!(company, admin)
    write_bundle(bundle_dir, records: [
      bundle_record("worker", aire_worker(11, first_name: "Ana", last_name: "Cruz")),
      bundle_record("time_entry", aire_time_entry(501, user_id: 11))
    ])
  end

  around do |example|
    saved = env_keys.to_h { |key| [ key, ENV[key] ] }
    example.run
  ensure
    saved.each { |key, value| ENV[key] = value }
    FileUtils.remove_entry(bundle_dir) if File.directory?(bundle_dir)
  end

  def run_task(name, **env)
    env_keys.each { |key| ENV.delete(key) }
    env.each { |key, value| ENV[key.to_s] = value.to_s }
    Rake::Task[name].reenable
    Rake::Task[name].invoke
  end

  def stored_count
    TenantScope.with_company(company.id) { ExternalWorkforceSnapshotRecord.where(company_id: company.id).count }
  end

  it "previews by default, imports with APPLY=true, then retrieves and verifies original evidence" do
    expect { run_task("workforce_history:import_snapshot", COMPANY_ID: company.id, BUNDLE_DIR: bundle_dir) }
      .to output(a_string_including("DRY RUN ONLY", '"bundle_matches": true')).to_stdout
    expect(stored_count).to eq(0)

    expect do
      run_task("workforce_history:import_snapshot", COMPANY_ID: company.id, EXPECTED_COMPANY_NAME: "Harbor Finch Kitchen",
        BUNDLE_DIR: bundle_dir, ACTOR_USER_ID: admin.id, APPLY: "true")
    end.to output(a_string_including('"status": "completed"', '"inserted": 2')).to_stdout
    expect(stored_count).to eq(2)

    expected = ExternalWorkforceHistory::Contract.canonical_json(aire_time_entry(501, user_id: 11))
    expect do
      run_task("workforce_history:verify_snapshot", COMPANY_ID: company.id, SNAPSHOT_KEY: "aire-full-2026-12-07",
        RECORD_TYPE: "time_entry", SOURCE_ID: "501")
    end.to output(a_string_including('"verified": true', Digest::SHA256.hexdigest(expected))).to_stdout

    expect do
      run_task("workforce_history:verify_snapshot", COMPANY_ID: company.id, SNAPSHOT_KEY: "aire-full-2026-12-07")
    end.to output(a_string_including('"verified": true', "CHECK ONLY")).to_stdout

    expect do
      run_task("workforce_history:verify_snapshot", COMPANY_ID: company.id, SNAPSHOT_KEY: "aire-full-2026-12-07",
        ACTOR_USER_ID: admin.id, APPLY: "true")
    end.to output(a_string_including('"status": "verified"')).to_stdout
  end

  it "refuses an actor without firm admin access and a mismatched company name" do
    expect do
      run_task("workforce_history:import_snapshot", COMPANY_ID: company.id, BUNDLE_DIR: bundle_dir, ACTOR_USER_ID: accountant.id,
        APPLY: "true")
    end.to raise_error(SystemExit).and output(a_string_including("actor_unauthorized")).to_stderr
    expect(stored_count).to eq(0)

    expect do
      run_task("workforce_history:import_snapshot", COMPANY_ID: company.id, EXPECTED_COMPANY_NAME: "Someone Else", BUNDLE_DIR: bundle_dir)
    end.to raise_error(SystemExit).and output(a_string_including("not \"Someone Else\"")).to_stderr
  end
end
