# frozen_string_literal: true

require "rails_helper"
require "rake"

RSpec.describe "workforce_history conversion rake tasks" do
  include ExternalWorkforceConversionHelpers

  let(:company) { aire_demo_company(name: "Harbor Finch Kitchen") }
  let(:admin) { create(:user, role: :org_admin, organization: company.organization, company: company) }
  let(:accountant) { create(:user, role: :accountant, organization: company.organization, company: company) }
  let!(:ana) { create(:employee, company: company, first_name: "Ana", last_name: "Cruz") }
  let(:env_keys) { %w[COMPANY_ID EXPECTED_COMPANY_NAME ACTOR_USER_ID APPLY SNAPSHOT_KEY LIMIT] }

  before do
    Rails.application.load_tasks unless Rake::Task.task_defined?("workforce_history:convert_snapshot")
    enable_phone_clock_for!(company, admin)
    snapshot = import_history!(company, admin, [
      bundle_record("worker", aire_worker(11, first_name: "Ana", last_name: "Cruz")),
      bundle_record("time_category", aire_category(1, name: "Front desk")),
      bundle_record("time_entry", aire_entry(501, user_id: 11, time_category_id: 1))
    ])
    match_worker!(company, admin, 11, ana)
    @snapshot = snapshot
  end

  around do |example|
    saved = env_keys.to_h { |key| [ key, ENV[key] ] }
    example.run
  ensure
    saved.each { |key, value| ENV[key] = value }
  end

  def run_task(name, **env)
    env_keys.each { |key| ENV.delete(key) }
    env.each { |key, value| ENV[key.to_s] = value.to_s }
    Rake::Task[name].reenable
    Rake::Task[name].invoke
  end

  def shifts
    TenantScope.with_company(company.id) { TimekeepingShift.count }
  end

  it "previews by default, converts with APPLY=true, resumes safely and then reconciles" do
    expect { run_task("workforce_history:convert_snapshot", COMPANY_ID: company.id, SNAPSHOT_KEY: @snapshot.snapshot_key) }
      .to output(a_string_including("PREVIEW ONLY", '"reconciled": false')).to_stdout
    expect(shifts).to eq(0)

    expect do
      run_task("workforce_history:convert_snapshot", COMPANY_ID: company.id, SNAPSHOT_KEY: @snapshot.snapshot_key, ACTOR_USER_ID: admin.id, APPLY: "true", LIMIT: 1)
    end.to output(a_string_including('"status": "in_progress"', '"processed": 1')).to_stdout
    expect(shifts).to eq(0)

    expect do
      run_task("workforce_history:convert_snapshot", COMPANY_ID: company.id, SNAPSHOT_KEY: @snapshot.snapshot_key, ACTOR_USER_ID: admin.id, APPLY: "true")
    end.to output(a_string_including('"status": "completed"', '"attempt_count": 2')).to_stdout
    expect(shifts).to eq(1)

    expect { run_task("workforce_history:reconcile_snapshot", COMPANY_ID: company.id, SNAPSHOT_KEY: @snapshot.snapshot_key) }
      .to output(a_string_including('"reconciled": true', '"unexplained_difference_total": 0')).to_stdout
  end

  it "needs a firm admin with access to apply" do
    expect do
      run_task("workforce_history:convert_snapshot", COMPANY_ID: company.id, SNAPSHOT_KEY: @snapshot.snapshot_key, ACTOR_USER_ID: accountant.id, APPLY: "true")
    end.to raise_error(SystemExit).and output(a_string_including("actor_unauthorized")).to_stderr
    expect(shifts).to eq(0)
  end
end
