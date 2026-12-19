# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261219150000_require_revoke_reason_on_employee_w9_invites")

RSpec.describe RequireRevokeReasonOnEmployeeW9Invites do
  include W9SpecHelpers

  let(:company) { create(:company) }
  let(:admin) { create(:user, role: :org_admin, company: company, organization: company.organization) }
  let(:contractor) do
    create(:employee, company: company, employment_type: "contractor", contractor_type: "individual",
      email: "jordan@example.test", ssn_encrypted: W9SpecHelpers::SYNTHETIC_SSN, w9_on_file: false)
  end

  def in_company(&) = TenantScope.with_company(company.id, &)

  def invite!(digit, **attributes)
    in_company { new_invite!(digit, **attributes) }
  end

  def new_invite!(digit, **attributes)
    EmployeeW9Invite.create!(company: company, employee: contractor, invited_by: admin, recipient_email: contractor.email,
      email_binding_confirmed_at: Time.current, email_binding_confirmed_by: admin, token_digest: digit * 64,
      status: "pending", expires_at: 1.day.from_now).tap { |invite| invite.update_columns(attributes) if attributes.any? }
  end

  def write(invite, **attributes)
    in_company { EmployeeW9Invite.transaction(requires_new: true) { invite.update_columns(attributes) } }
  end

  def row(id) = in_company { EmployeeW9Invite.where(id: id).pick(Arel.sql("to_jsonb(employee_w9_invites)")) }

  def migrate(direction)
    ActiveRecord::Migration.suppress_messages { described_class.new.migrate(direction) }
  end

  it "refuses a revoked link without a reason, and allows every other state" do
    invite = invite!("a")
    expect { write(invite, status: "revoked", revoked_at: Time.current) }
      .to raise_error(ActiveRecord::StatementInvalid, /revoked_reason_required_check/)
    %w[pending completed expired].each { |status| expect { write(invite, status: status) }.not_to raise_error }
    expect { write(invite, status: "revoked", revoked_at: Time.current, revoke_reason: "email_changed") }.not_to raise_error
  end

  it "refuses it in the model too, before the database does" do
    invite = invite!("a")
    expect(in_company { invite.update(status: "revoked", revoked_at: Time.current) }).to be(false)
    expect(invite.errors[:revoke_reason]).to be_present
  end

  it "fills only revoked links that have no reason, and leaves every other row alone" do
    migrate(:down)
    legacy = invite!("a", status: "revoked", revoked_at: 2.days.ago)
    closed = invite!("b", status: "revoked", revoked_at: 1.day.ago, revoke_reason: "paper_received", revoked_by_id: admin.id)
    open = invite!("c")
    done = invite!("d", status: "completed", completed_at: Time.current)
    lapsed = invite!("e", status: "expired")
    before = [ closed, open, done, lapsed ].to_h { |invite| [ invite.id, row(invite.id) ] }

    migrate(:up)

    expect(in_company { legacy.reload }).to have_attributes(status: "revoked", revoke_reason: "reissued", revoked_by_id: nil)
    before.each { |id, saved| expect(row(id)).to eq(saved) }
  end

  it "rolls back, keeping the filled reasons, and runs again" do
    migrate(:down)
    legacy = invite!("a", status: "revoked", revoked_at: 2.days.ago)
    migrate(:up)
    migrate(:down)
    expect(in_company { legacy.reload.revoke_reason }).to eq("reissued")
    expect { write(invite!("b"), status: "revoked", revoked_at: Time.current) }.not_to raise_error
    migrate(:up)
    expect(in_company { EmployeeW9Invite.where(status: "revoked", revoke_reason: nil).count }).to eq(0)
    expect(EmployeeW9Invite.connection.select_value(<<~SQL)).to be(true)
      SELECT convalidated FROM pg_constraint WHERE conname = 'w9_invites_revoked_reason_required_check'
    SQL
  end
end
