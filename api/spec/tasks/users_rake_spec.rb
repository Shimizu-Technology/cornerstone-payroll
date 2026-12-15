# frozen_string_literal: true

require "rails_helper"
require "rake"

RSpec.describe "users:set_view_as_allowed rake task", :rls do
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

  def run_task(email:, allowed:, operator: nil)
    email.nil? ? ENV.delete("EMAIL") : ENV["EMAIL"] = email
    allowed.nil? ? ENV.delete("ALLOWED") : ENV["ALLOWED"] = allowed
    operator.nil? ? ENV.delete("OPERATOR") : ENV["OPERATOR"] = operator
    task = Rake::Task["users:set_view_as_allowed"]
    task.reenable
    task.invoke
  end

  def as_system(&block)
    TenantScope.as_system(reason: "users rake spec reads", &block)
  end

  def audit_rows
    as_system { AuditLog.where(action: "users#set_view_as_allowed").to_a }
  end

  def view_as_allowed?(user)
    as_system { user.reload.view_as_allowed }
  end

  def open_grant(staff)
    as_system do
      ViewAsGrant.create!(company: company, staff_user: staff, target_user: create(:user, role: :client, organization: organization, company: company),
        reason: "Check a view", token_digest: SecureRandom.hex(32), expires_at: 20.minutes.from_now)
    end
  end

  def expect_refusal(message, **args)
    expect { run_task(**args) }
      .to raise_error(SystemExit) { |error| expect(error.status).to eq(1) }
      .and output(message).to_stderr
    expect(audit_rows).to be_empty
  end

  it "runs with the RLS guard in raise mode" do
    expect(RlsContextGuard.mode).to eq("raise")
  end

  it "grants View-As, prints before and after, and audits the change as a system job" do
    expect { run_task(email: "support@example.com", allowed: "true") }
      .to output(/user=#{admin.id} before=false after=true\n/).to_stdout

    expect(view_as_allowed?(admin)).to be(true)
    log = audit_rows.sole
    expect(log).to have_attributes(
      actor_type: "system_job", actor_name: "users:set_view_as_allowed", user_id: nil,
      record_type: "users", record_id: admin.id, event_category: "security", organization_id: organization.id, company_id: nil
    )
    expect(log.metadata).to eq("view_as_allowed" => { "before" => false, "after" => true }, "ended_view_as_grant_ids" => [])
  end

  it "names the operator when OPERATOR is given" do
    expect { run_task(email: "support@example.com", allowed: "true", operator: "Lead on call") }.to output.to_stdout

    expect(audit_rows.sole).to have_attributes(actor_type: "operator", actor_name: "Lead on call", user_id: nil)
  end

  it "is idempotent: a rerun changes nothing and writes no audit row" do
    expect { run_task(email: "support@example.com", allowed: "true") }.to output.to_stdout

    expect { run_task(email: "support@example.com", allowed: "true") }
      .to output(/before=true after=true \(no change\)/).to_stdout
    expect(audit_rows.count).to eq(1)
  end

  it "removes View-As and ends the staff member's open support views in the same change" do
    as_system { admin.update!(view_as_allowed: true) }
    grant = open_grant(admin)
    other_staff = create(:user, role: :super_admin, organization: organization, company: company)
    other_grant = open_grant(other_staff)

    expect { run_task(email: "support@example.com", allowed: "false") }
      .to output(/before=true after=false ended_support_views=1\n/).to_stdout

    expect(view_as_allowed?(admin)).to be(false)
    as_system do
      expect(grant.reload.ended_at).to be_present
      expect(other_grant.reload.ended_at).to be_nil
      expect(AuditLog.where(action: "view_as#ended", record_id: grant.id).sole).to have_attributes(user_id: admin.id, view_as_grant_id: grant.id)
    end
    expect(audit_rows.sole.metadata).to eq("view_as_allowed" => { "before" => true, "after" => false }, "ended_view_as_grant_ids" => [ grant.id ])
  end

  it "still ends open support views when the permission is already off, then is a no-op" do
    grant = open_grant(admin)

    expect { run_task(email: "support@example.com", allowed: "false") }
      .to output(/before=false after=false \(no change\) ended_support_views=1\n/).to_stdout
    as_system { expect(grant.reload.ended_at).to be_present }
    expect(audit_rows.sole.metadata["ended_view_as_grant_ids"]).to eq([ grant.id ])

    expect { run_task(email: "support@example.com", allowed: "false") }
      .to output(/before=false after=false \(no change\)\n/).to_stdout
    expect(audit_rows.count).to eq(1)
  end

  it "removes View-As from an inactive super_admin" do
    as_system { admin.update_columns(view_as_allowed: true, active: false) }

    expect { run_task(email: "support@example.com", allowed: "false") }.to output(/before=true after=false/).to_stdout
    expect(view_as_allowed?(admin)).to be(false)
  end

  describe "refusals (exit 1, no change, no audit row)" do
    it "refuses a user who is not super_admin" do
      manager = create(:user, role: :manager, organization: organization, company: company, email: "manager@example.com")

      expect_refusal(/role=manager is not super_admin/, email: "manager@example.com", allowed: "true")
      expect(view_as_allowed?(manager)).to be(false)
    end

    it "refuses an inactive super_admin with ALLOWED=true" do
      as_system { admin.update_columns(active: false) }

      expect_refusal(/user=#{admin.id} is inactive; only ALLOWED=false is accepted/, email: "support@example.com", allowed: "true")
      expect(view_as_allowed?(admin)).to be(false)
    end

    it "refuses an email that matches two logins differing only by case, printing only their ids" do
      twin = create(:user, role: :super_admin, organization: organization, company: company, email: "twin@example.com")
      as_system { twin.update_columns(email: "SUPPORT@example.com") }

      expect_refusal(/more than one user matches that email \(user ids #{[ admin.id, twin.id ].sort.join(',')}\)/,
        email: "support@example.com", allowed: "true")
      expect(view_as_allowed?(admin)).to be(false)
      expect(view_as_allowed?(twin)).to be(false)
    end

    it "refuses an unknown email" do
      expect_refusal(/no user with that email/, email: "nobody@example.com", allowed: "true")
    end

    it "refuses a missing or blank EMAIL" do
      expect_refusal(/EMAIL=\.\.\. is required/, email: nil, allowed: "true")
      expect_refusal(/EMAIL=\.\.\. is required/, email: "   ", allowed: "true")
    end

    it "refuses a missing ALLOWED or a value other than true or false" do
      expect_refusal(/ALLOWED must be true or false/, email: "support@example.com", allowed: nil)
      expect_refusal(/ALLOWED must be true or false/, email: "support@example.com", allowed: "yes")
      expect(view_as_allowed?(admin)).to be(false)
    end
  end
end
