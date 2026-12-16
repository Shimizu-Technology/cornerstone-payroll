# frozen_string_literal: true

require "rails_helper"
require "rake"

RSpec.describe "timekeeping native Payroll time authorization tasks" do
  include NativeTimePayFixture
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:company) { native_pay_company!(organization: organization) }
  let(:admin) { create(:user, role: :org_admin, organization: organization, company: company) }

  before do
    Rails.application.load_tasks unless Rake::Task.task_defined?("timekeeping:authorize_native_pay")
    travel_to Time.find_zone!(NativeTimePayFixture::GUAM).local(2026, 12, 20, 9)
    # The context guard turns a company scope opened inside the system scope into an error.
    allow(RlsContextGuard).to receive(:enabled?).and_return(true)
    native_pay_setup!(company, admin)
  end

  around do |example|
    keys = %w[COMPANY_ID EXPECTED_COMPANY_NAME STARTS_ON ENDS_ON ACTOR_USER_ID REASON AUTHORIZATION_ID APPLY]
    saved = keys.index_with { |key| ENV[key] }
    keys.each { |key| ENV[key] = nil }
    example.run
  ensure
    saved.each { |key, value| ENV[key] = value }
  end

  def invoke(name)
    task = Rake::Task[name]
    task.reenable
    task.invoke
  end

  def authorize_env!(apply:)
    ENV.update("COMPANY_ID" => company.id.to_s, "EXPECTED_COMPANY_NAME" => company.name, "STARTS_ON" => "2026-12-06",
      "ACTOR_USER_ID" => admin.id.to_s, "REASON" => "Rehearse Payroll time paying the demo kitchen",
      "APPLY" => apply ? "true" : nil)
  end

  def authorizations
    TenantScope.as_system(reason: "Read Payroll time authorizations") { NativeTimePayAuthorization.where(company_id: company.id).to_a }
  end

  it "shows a dry run without writing anything" do
    authorize_env!(apply: false)

    expect { invoke("timekeeping:authorize_native_pay") }
      .to output(/active_authorizations=none.*DRY RUN ONLY/m).to_stdout
    expect(authorizations).to be_empty
  end

  it "authorizes and then revokes with the RLS context guard on" do
    authorize_env!(apply: true)

    expect { invoke("timekeeping:authorize_native_pay") }.to output(/OK    authorization=#\d+ starts_on=2026-12-06/).to_stdout
    authorization = authorizations.sole
    expect(authorization.revoked_at).to be_nil

    ENV.update("AUTHORIZATION_ID" => authorization.id.to_s, "ACTOR_USER_ID" => admin.id.to_s,
      "REASON" => "Revoked after the rehearsal closed", "APPLY" => "true")
    expect { invoke("timekeeping:revoke_native_pay") }.to output(/OK    revoked authorization=##{authorization.id}/).to_stdout
    expect(authorizations.sole.revoked_at).to be_present
  end

  it "stops with a plain failure for a company name that does not match" do
    authorize_env!(apply: true)
    ENV["EXPECTED_COMPANY_NAME"] = "Some Other Company"

    expect { invoke("timekeeping:authorize_native_pay") }.to raise_error(SystemExit).and output(/FAIL  timekeeping:authorize_native_pay/).to_stderr
    expect(authorizations).to be_empty
  end
end
