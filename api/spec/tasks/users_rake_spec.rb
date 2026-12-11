# frozen_string_literal: true

require "rails_helper"
require "rake"

RSpec.describe "users:set_view_as_allowed rake task" do
  let(:organization) { create(:organization) }
  let(:company) { create(:company, organization: organization) }
  let!(:admin) { create(:user, role: :super_admin, organization: organization, company: company, email: "Support@example.com") }

  before(:all) do
    Rails.application.load_tasks unless Rake::Task.task_defined?("users:set_view_as_allowed")
  end

  around do |example|
    original_env = ENV.to_h
    example.run
  ensure
    ENV.replace(original_env)
  end

  def run_task(email:, allowed:)
    ENV["EMAIL"] = email
    ENV["ALLOWED"] = allowed
    task = Rake::Task["users:set_view_as_allowed"]
    task.reenable
    task.invoke
  end

  def audit_rows
    AuditLog.where(action: "users#set_view_as_allowed", record_id: admin.id)
  end

  it "grants View-As, prints before and after, and audits the change as a system job" do
    expect { run_task(email: "support@example.com", allowed: "true") }
      .to output(/user=#{admin.id} before=false after=true\n/).to_stdout

    expect(admin.reload.view_as_allowed).to be(true)
    log = audit_rows.sole
    expect(log).to have_attributes(
      actor_type: "system_job", actor_name: "users:set_view_as_allowed", user_id: nil,
      record_type: "User", event_category: "security", organization_id: organization.id, company_id: company.id
    )
    expect(log.metadata).to eq("view_as_allowed" => { "before" => false, "after" => true })
  end

  it "is idempotent: a rerun changes nothing and writes no audit row" do
    expect { run_task(email: "support@example.com", allowed: "true") }.to output.to_stdout

    expect { run_task(email: "support@example.com", allowed: "true") }
      .to output(/before=true after=true \(no change\)/).to_stdout
    expect(audit_rows.count).to eq(1)
  end

  it "removes View-As" do
    admin.update!(view_as_allowed: true)

    expect { run_task(email: "support@example.com", allowed: "false") }
      .to output(/before=true after=false\n/).to_stdout
    expect(admin.reload.view_as_allowed).to be(false)
    expect(audit_rows.sole.metadata).to eq("view_as_allowed" => { "before" => true, "after" => false })
  end

  it "refuses a user who is not super_admin" do
    manager = create(:user, role: :manager, organization: organization, company: company, email: "manager@example.com")

    expect { run_task(email: "manager@example.com", allowed: "true") }
      .to raise_error(SystemExit).and output(/role=manager is not super_admin/).to_stderr
    expect(manager.reload.view_as_allowed).to be(false)
    expect(AuditLog.where(action: "users#set_view_as_allowed")).to be_empty
  end

  it "refuses an unknown email or an ALLOWED value other than true or false" do
    expect { run_task(email: "nobody@example.com", allowed: "true") }
      .to raise_error(SystemExit).and output(/no user with that email/).to_stderr
    expect { run_task(email: "support@example.com", allowed: "yes") }
      .to raise_error(SystemExit).and output(/ALLOWED must be true or false/).to_stderr
    expect(admin.reload.view_as_allowed).to be(false)
  end
end
