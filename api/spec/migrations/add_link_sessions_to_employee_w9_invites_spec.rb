# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261219100000_add_link_sessions_to_employee_w9_invites")

RSpec.describe AddLinkSessionsToEmployeeW9Invites do
  include W9SpecHelpers

  let(:company) { create(:company) }
  let(:admin) { create(:user, role: :org_admin, company: company, organization: company.organization) }
  let(:invite) do
    contractor = create(:employee, company: company, employment_type: "contractor", contractor_type: "individual",
      email: "jordan@example.test", ssn_encrypted: W9SpecHelpers::SYNTHETIC_SSN, w9_on_file: false)
    EmployeeW9Invite.create!(company: company, employee: contractor, invited_by: admin, recipient_email: contractor.email,
      email_binding_confirmed_at: Time.current, email_binding_confirmed_by: admin, token_digest: "a" * 64,
      status: "pending", expires_at: 1.day.from_now)
  end

  around { |example| TenantScope.with_company(company.id) { example.run } }

  before { invite }

  def write(**attributes)
    EmployeeW9Invite.transaction(requires_new: true) { invite.update_columns(attributes) }
  end

  it "accepts a link session only as a digest with an expiry" do
    expect { write(exchange_session_digest: "a" * 64) }.to raise_error(ActiveRecord::StatementInvalid, /exchange_expiry_check/)
    expect { write(exchange_session_expires_at: Time.current) }.to raise_error(ActiveRecord::StatementInvalid, /exchange_expiry_check/)
    expect { write(exchange_session_digest: "raw-token", exchange_session_expires_at: Time.current) }
      .to raise_error(ActiveRecord::StatementInvalid, /exchange_digest_check/)
    expect { write(exchange_session_digest: "a" * 64, exchange_session_expires_at: Time.current) }.not_to raise_error
  end

  # A revoked link without a reason is refused from slice 1b on
  # (require_revoke_reason_on_employee_w9_invites_spec.rb).
  it "accepts only a known reason, and only on a revoked link" do
    expect { write(revoke_reason: "reissued") }.to raise_error(ActiveRecord::StatementInvalid, /revoke_reason_check/)
    expect { write(status: "revoked", revoked_at: Time.current, revoke_reason: "because") }
      .to raise_error(ActiveRecord::StatementInvalid, /revoke_reason_check/)
    EmployeeW9Invite::REVOKE_REASONS.each do |reason|
      expect { write(status: "revoked", revoked_at: Time.current, revoke_reason: reason) }.not_to raise_error
    end
    expect(described_class::REASONS).to eq(EmployeeW9Invite::REVOKE_REASONS)
  end

  it "rolls back and runs again over links that already exist" do
    columns = %w[exchange_session_digest exchange_session_expires_at revoke_reason revoked_by_id]
    present = -> { EmployeeW9Invite.connection.columns(:employee_w9_invites).map(&:name) & columns }
    write(status: "revoked", revoked_at: Time.current, revoke_reason: "reissued")
    ActiveRecord::Migration.suppress_messages do
      described_class.new.migrate(:down)
      expect(present.call).to be_empty
      described_class.new.migrate(:up)
    end
    expect(present.call).to match_array(columns)
    expect(EmployeeW9Invite.where(id: invite.id).pick(:status, :revoke_reason)).to eq([ "revoked", nil ])
  ensure
    EmployeeW9Invite.reset_column_information
  end

  it "keeps the user who closed a link" do
    closer = create(:user, role: :org_admin, company: company, organization: company.organization)
    write(status: "revoked", revoked_at: Time.current, revoke_reason: "cancelled", revoked_by_id: closer.id)
    expect { EmployeeW9Invite.transaction(requires_new: true) { User.where(id: closer.id).delete_all } }
      .to raise_error(ActiveRecord::InvalidForeignKey)
  end
end
