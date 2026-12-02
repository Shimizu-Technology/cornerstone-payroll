# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Digital W-9 RLS and append-only protections", :rls do
  include EnforcedRlsHelpers
  include W9SpecHelpers

  let(:connection) { ActiveRecord::Base.connection }

  before { stub_w9_fingerprint_key! }

  def seed_contractor_w9(company, suffix)
    TenantScope.with_company(company.id) do
      admin = create(:user, role: :org_admin, company: company, organization: company.organization, clerk_id: "w9_rls_#{suffix}")
      contractor = create(:employee, company: company, employment_type: "contractor", contractor_type: "individual",
        email: "contractor-#{suffix}@example.test", ssn_encrypted: "900-43-1#{suffix}0", w9_on_file: false)
      enable_w9_digital!(company, admin)
      ceremony = W9CeremonyVersion.where(status: "approved").first || create_approved_w9_ceremony!
      invite_result = W9InviteService.create!(
        company: company, employee: contractor, actor: admin,
        recipient_email: contractor.email, email_binding_confirmed: true
      )
      otp = W9InviteService.send_otp!(invite: invite_result.invite)
      verified = W9InviteService.verify_otp!(invite: invite_result.invite, code: otp)
      entries = synthetic_w9_entries("tin" => "900-43-1#{suffix}0")
      built = W9PayloadBuilder.new(entries).call!
      signed = W9SigningService.new(
        company: company, employee: contractor, entries: entries,
        payload_sha256: built.payload_sha256, typed_name: "Jordan Synthetic",
        ceremony_version_id: ceremony.id, invite: verified.invite,
        auth_method: "invite_email_otp", verified_at: verified.invite.otp_verified_at,
        session_ref_sha256: verified.invite.otp_session_digest,
        ip_address: "127.0.0.1", user_agent: "RSpec"
      ).call!
      [ contractor, admin, ceremony, invite_result.invite, signed.submission, signed.review_request ]
    end
  end

  it "isolates invites, submissions, and review requests across tenants under RLS_CONTEXT_GUARD_MODE=raise" do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    a, _admin_a, ceremony, invite_a, sub_a, rev_a = seed_contractor_w9(create(:company), "01")
    _b, _admin_b, _, invite_b, sub_b, rev_b = seed_contractor_w9(create(:company), "02")
    connection.execute("SET CONSTRAINTS ALL IMMEDIATE")
    enforce_as_runtime_role!

    expect { EmployeeW9Invite.limit(1).load }.to raise_error(TenantScope::MissingContextError, /employee_w9_invites/)
    expect { EmployeeW9Submission.limit(1).load }.to raise_error(TenantScope::MissingContextError, /employee_w9_submissions/)
    expect { EmployeeW9ReviewRequest.limit(1).load }.to raise_error(TenantScope::MissingContextError, /employee_w9_review_requests/)

    # Global ceremony table remains readable without company scope.
    expect(W9CeremonyVersion.find_by(id: ceremony.id)).to eq(ceremony)

    TenantScope.with_company(a.company_id) do
      expect(EmployeeW9Invite.ids).to eq([ invite_a.id ])
      expect(EmployeeW9Submission.without_tin.ids).to eq([ sub_a.id ])
      expect(EmployeeW9ReviewRequest.ids).to eq([ rev_a.id ])
      expect(EmployeeW9Invite.find_by(id: invite_b.id)).to be_nil
      expect(EmployeeW9Submission.without_tin.find_by(id: sub_b.id)).to be_nil
      expect(EmployeeW9ReviewRequest.find_by(id: rev_b.id)).to be_nil
    end
  end

  it "blocks update, delete, and truncate on w9_ceremony_versions and employee_w9_submissions at the database" do
    contractor, _admin, ceremony, _invite, submission, = seed_contractor_w9(create(:company), "01")
    TenantScope.with_company(contractor.company_id) do
      { w9_ceremony_versions: ceremony.id, employee_w9_submissions: submission.id }.each do |table, id|
        [ "UPDATE #{table} SET id = id WHERE id = #{id}", "DELETE FROM #{table} WHERE id = #{id}", "TRUNCATE #{table} CASCADE" ].each do |sql|
          expect do
            EmployeeW9Submission.transaction(requires_new: true) { connection.execute(sql) }
          end.to raise_error(ActiveRecord::StatementInvalid, /append-only/)
        end
      end
    end
  end
end
