# frozen_string_literal: true

require "rails_helper"

RSpec.describe W9Routes do
  include W9SpecHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:company) { create(:company) }
  let(:admin) { create(:user, role: :org_admin, company: company, organization: company.organization) }
  let(:contractor) do
    create(:employee, company: company, employment_type: "contractor", contractor_type: "individual",
      first_name: "Jordan", last_name: "Synthetic", email: "jordan@example.test", hire_date: Date.new(2026, 1, 5),
      ssn_encrypted: W9SpecHelpers::SYNTHETIC_SSN, w9_on_file: false)
  end
  let(:portal_user) { create(:user, role: :portal_employee, company: company, organization: company.organization) }
  let(:app_link) { EmployeeAccountLink.create!(company: company, employee: contractor, user: portal_user, status: "active") }
  let(:live) do
    { otp_digest: "1" * 64, otp_expires_at: 5.minutes.from_now, otp_session_digest: "2" * 64, otp_verified_at: Time.current,
      exchange_session_digest: "3" * 64, exchange_session_expires_at: 5.minutes.from_now, w9_signing_preview: { "v" => 1 } }
  end

  around { |example| TenantScope.with_company(company.id) { example.run } }

  before do
    stub_w9_fingerprint_key!
    create_approved_w9_ceremony!
    enable_w9_digital!(company, admin)
  end

  def invite!
    W9InviteService.create!(company: company, employee: contractor, actor: admin,
      recipient_email: contractor.email, email_binding_confirmed: true).invite
  end

  def live_invite! = invite!.tap { |invite| invite.update!(live) }

  def verified_args(invite)
    verify_w9_code!(invite, send_w9_code!(invite))
    { company: company, employee: contractor, entries: synthetic_w9_entries, invite: invite.reload,
      auth_method: "invite_email_otp", session_ref_sha256: invite.otp_session_digest, ip_address: "127.0.0.1", user_agent: "RSpec" }
  end

  def sign_args(args)
    preview = W9SigningService.new(**args).preview!
    args.merge(payload_sha256: preview[:payload_sha256], preview_token: preview[:preview_token],
      ceremony_version_id: preview[:ceremony][:id], typed_name: "Jordan Synthetic")
  end

  it "closes every other open link and app preview, and clears everything that could reopen them" do
    first = live_invite!
    # The database allows more than one open link, whatever the services do.
    second = EmployeeW9Invite.create!(first.attributes.except("id", *live.keys.map(&:to_s)).merge("token_digest" => "b" * 64))
    second.update!(live.merge(otp_session_digest: "4" * 64, exchange_session_digest: "5" * 64))
    app_link.update!(w9_signing_preview: { "v" => 1 })

    Employee.transaction do
      company.lock!
      contractor.lock!
      described_class.close_others!(employee: contractor, keep: first, reason: "signed_elsewhere", actor: admin)
    end

    expect(first.reload.status).to eq("pending")
    expect(second.reload).to have_attributes(status: "revoked", revoke_reason: "signed_elsewhere", revoked_by_id: admin.id, **described_class::CLEARED)
    expect(app_link.reload.w9_signing_preview).to be_nil
    audit = AuditLog.where(action: "employee_w9#routes_closed").sole
    expect(audit.metadata).to include("reason" => "signed_elsewhere", "invite_ids" => [ second.id ], "cleared_app_previews" => 1)
  end

  it "locks invites, then app links, then open W-9 requests, each in id order" do
    live_invite!
    app_link.update!(w9_signing_preview: { "v" => 1 })
    locks = []
    collect = ->(*, payload) { locks << payload[:sql] if payload[:sql].match?(/FOR (UPDATE|NO KEY UPDATE)/) }
    Employee.transaction do
      contractor.lock!
      ActiveSupport::Notifications.subscribed(collect, "sql.active_record") do
        described_class.close_others!(employee: contractor, reason: "cancelled", actor: admin)
      end
    end
    expect(locks.map { |sql| sql[/FROM "([^"]+)"/, 1] }).to eq(%w[employees employee_w9_invites employee_account_links onboarding_form_requests])
    expect(locks.drop(1)).to all(match(/ORDER BY "[a-z0-9_]+"."id" ASC FOR UPDATE( SKIP LOCKED)?\z/))
  end

  it "writes nothing when there is nothing open, and refuses an unknown reason" do
    Employee.transaction do
      contractor.lock!
      expect { described_class.close_others!(employee: contractor, reason: "cancelled") }.not_to change(AuditLog, :count)
      expect { described_class.close_others!(employee: contractor, reason: "because") }.to raise_error(ArgumentError)
    end
  end

  it "closes the old link when a new one is sent" do
    old = live_invite!
    fresh = invite!
    expect(old.reload).to have_attributes(status: "revoked", revoke_reason: "reissued", revoked_by_id: admin.id, **described_class::CLEARED)
    expect(fresh.status).to eq("pending")
  end

  it "won't send a link to a terminated contractor" do
    contractor.update!(status: "terminated", termination_date: Date.current)
    expect { invite! }.to raise_error(W9InviteService::Error, /terminated/)
  end

  it "stops a link and its preview when a paper W-9 arrives, and keeps the paper" do
    enable_signed_form_uploads!(company, admin)
    args = sign_args(verified_args(invite!))
    app_link.update!(w9_signing_preview: { "v" => 1 })

    paper = W9PaperUploadService.new(company: company, employee: contractor, actor: admin, file: synthetic_pdf_upload,
      received_on: Date.current, legibility_confirmed: true).call!

    expect(args[:invite].reload).to have_attributes(status: "revoked", revoke_reason: "paper_received", **described_class::CLEARED)
    expect(app_link.reload.w9_signing_preview).to be_nil
    expect { W9SigningService.new(**args).call! }.to raise_error(W9InviteService::Unavailable)
    expect(contractor.reload && EmployeeW9Submission.where(employee: contractor).ids).to eq([ paper.submission.id ])
    expect(paper.review_request.reload.status).to eq("pending")
  end

  it "keeps the link open when the paper upload fails" do
    enable_signed_form_uploads!(company, admin)
    invite = live_invite!
    allow(EmployeeW9ReviewRequest).to receive(:create!).and_raise(ActiveRecord::RecordInvalid)
    expect do
      W9PaperUploadService.new(company: company, employee: contractor, actor: admin, file: synthetic_pdf_upload,
        received_on: Date.current, legibility_confirmed: true).call!
    end.to raise_error(ActiveRecord::RecordInvalid)
    expect(invite.reload).to have_attributes(status: "pending", otp_session_digest: "2" * 64)
  end

  it "accepts paper for a contractor with no link, in a real company without approved wording" do
    allow_any_instance_of(W9CeremonyVersion).to receive(:usable_for_company?).and_return(false)
    enable_signed_form_uploads!(company, admin)
    result = W9PaperUploadService.new(company: company, employee: contractor, actor: admin, file: synthetic_pdf_upload,
      received_on: Date.current, legibility_confirmed: true).call!
    expect(result.review_request.status).to eq("pending")
    expect(AuditLog.where(action: "employee_w9#routes_closed")).to be_empty
  end

  it "clears the app preview when the emailed link signs, and finishes its own link cleanly" do
    app_link.update!(w9_signing_preview: { "v" => 1 })
    args = sign_args(verified_args(invite!))
    W9SigningService.new(**args).call!
    expect(args[:invite].reload).to have_attributes(status: "completed", revoke_reason: nil, **described_class::CLEARED)
    expect(app_link.reload.w9_signing_preview).to be_nil
  end

  %w[terminated deactivated reclassified].each do |reason|
    it "closes links when the contractor is #{reason}" do
      invite = live_invite!
      service = EmployeeStatusTransitionService.new(employee: contractor, actor: admin)
      case reason
      when "terminated" then service.terminate!(effective_date: PayrollBusinessClock.today, reason_category: "other")
      when "deactivated" then service.deactivate!(effective_date: PayrollBusinessClock.today, reason_category: "other")
      else
        EmployeeClassificationTransitionService.new(employee: contractor, actor: create(:user, company: company, role: "super_admin"),
          attributes: { employment_type: "hourly", effective_date: Date.current.iso8601, reason: "Synthetic transition",
            pay_rate: 12, pay_frequency: "semimonthly", filing_status: "single", ssn: W9SpecHelpers::SYNTHETIC_SSN,
            ssn_confirmation: W9SpecHelpers::SYNTHETIC_SSN }).call
      end
      expect(invite.reload).to have_attributes(status: "revoked", revoke_reason: reason, **described_class::CLEARED)
      expect(invite.revoked_by_id).to be_present
    end
  end

  it "closes a stale link found by signing, and keeps it closed" do
    args = sign_args(verified_args(invite!))
    Employee.where(id: contractor.id).update_all(email: "moved@example.test")
    expect { W9SigningService.new(**args).call! }.to raise_error(W9InviteService::Unavailable)
    expect(args[:invite].reload).to have_attributes(status: "revoked", revoke_reason: "email_changed")
    expect(EmployeeW9Submission.where(employee: contractor)).to be_empty
  end
end
