# frozen_string_literal: true

require "rails_helper"

# Onboarding slice 3: W-9 Apply guards, IRS TIN match results, and the e-signed
# W-9 rule for client managers (spec v5 §8.1, acceptance tests 13 and 19).
RSpec.describe W9ApplyGuards do
  include W9SpecHelpers

  let(:company) { create(:company) }
  let(:admin) { create(:user, role: :org_admin, company: company, organization: company.organization, clerk_id: "clerk_s3g_admin") }
  let(:manager) do
    create(:user, :with_client_assignment, role: :client, client_access_level: "manager", company: company,
      organization: company.organization, clerk_id: "clerk_s3g_manager")
  end
  let(:contractor) do
    create(:employee, company: company, employment_type: "contractor", contractor_type: "individual",
      first_name: "Jordan", last_name: "Synthetic", email: "jordan@example.test", ssn_encrypted: W9SpecHelpers::SYNTHETIC_SSN,
      address_line1: "1 Old Rd", city: "Tamuning", state: "GU", zip: "96913", w9_on_file: false)
  end

  before { stub_w9_fingerprint_key! }

  def sign_via_invite!(entries, employee: contractor)
    ceremony = W9CeremonyVersion.where(status: "approved").first || create_approved_w9_ceremony!
    invite = W9InviteService.create!(company: company, employee: employee, actor: admin,
      recipient_email: employee.email, email_binding_confirmed: true).invite
    verified = W9InviteService.verify_otp!(invite: invite, code: W9InviteService.send_otp!(invite: invite))
    args = {
      company: company, employee: employee, entries: entries, ceremony_version_id: ceremony.id, invite: verified.invite,
      auth_method: "invite_email_otp", session_ref_sha256: verified.invite.otp_session_digest,
      ip_address: "127.0.0.1", user_agent: "RSpec"
    }
    preview = W9SigningService.new(**args).preview!
    W9SigningService.new(**args, payload_sha256: preview.fetch(:payload_sha256), preview_token: preview.fetch(:preview_token),
      typed_name: "Jordan Synthetic").call!.review_request
  end

  def open_form_requests!
    ClientOperatingProfile.create!(
      ClientOperatingProfiles::LegacyProfileBuilder.attributes_for(company, effective_on: Date.new(2026, 1, 1)).merge(client_portal_enabled: true)
    )
    ModuleSwitch.turn_on!(company, "hr.checklists", actor: admin, expected_id: nil)
    ModuleSwitch.turn_on!(company, ModuleSwitch::FORM_REQUESTS_KEY, actor: admin, expected_id: nil,
      checks: { "manager_two_step" => "Synthetic", "manager_walkthrough" => "Synthetic" }, session_claims: second_factor_claims(admin))
  end

  describe "test 13: a TIN already on another worker" do
    it "stops Apply and names the other contractor, and lets it through once that record is fixed" do
      TenantScope.with_company(company.id) do
        enable_w9_digital!(company, admin)
        other = create(:employee, company: company, employment_type: "contractor", contractor_type: "individual",
          first_name: "Riley", last_name: "Other", ssn_encrypted: W9SpecHelpers::SYNTHETIC_SSN)
        review = sign_via_invite!(synthetic_w9_entries)

        expect { W9ReviewDecision.new(review_request: review, actor: admin).apply! }
          .to raise_error(W9ReviewDecision::Invalid, /Riley Other already has this taxpayer ID at this company/)
        expect(review.reload).to be_pending

        other.update!(ssn_encrypted: "899-43-5050")
        W9ReviewDecision.new(review_request: review, actor: admin).apply!
        expect(review.reload.status).to eq("applied")
      end
    end

    it "doesn't count a W-2 record for the same person, which never gets a 1099" do
      TenantScope.with_company(company.id) do
        enable_w9_digital!(company, admin)
        create(:employee, company: company, first_name: "Jordan", last_name: "Synthetic", ssn_encrypted: W9SpecHelpers::SYNTHETIC_SSN)
        review = sign_via_invite!(synthetic_w9_entries)

        W9ReviewDecision.new(review_request: review, actor: admin).apply!
        expect(review.reload.status).to eq("applied")
      end
    end
  end

  describe "replacing a different TIN on file" do
    it "needs a tick and a reason, audits it without the TIN, and emails the contractor after commit" do
      TenantScope.with_company(company.id) do
        enable_w9_digital!(company, admin)
        review = sign_via_invite!(synthetic_w9_entries("tin" => W9SpecHelpers::SYNTHETIC_SSN_NEW))
        detail = W9ReviewDetails.new(review, actor: admin).detail
        expect(detail[:tin_replacement]).to include(current_masked_tin: a_string_ending_with("1010"),
          proposed_masked_tin: a_string_ending_with("2020"))

        allow(W9Notifications::TinReplacedEmail).to receive(:deliver).and_return(:sent)
        expect { W9ReviewDecision.new(review_request: review, actor: admin).apply!(tin_replacement: { confirmed: true, reason: "" }) }
          .to raise_error(W9ReviewDecision::Invalid, /ending 1010 with one ending 2020/)
        expect { W9ReviewDecision.new(review_request: review, actor: admin).apply!(tin_replacement: { confirmed: true, reason: "New SSN 899-43-2020" }) }
          .to raise_error(W9ReviewDecision::Invalid, /Remove taxpayer IDs/)
        expect(W9Notifications::TinReplacedEmail).not_to have_received(:deliver)

        W9ReviewDecision.new(review_request: review, actor: admin)
          .apply!(tin_replacement: { confirmed: "true", reason: "Contractor corrected a typo" })
        expect(contractor.reload.ssn_digits).to eq("899432020")
        expect(W9Notifications::TinReplacedEmail).to have_received(:deliver).with(employee: contractor, review: review).once

        audit = AuditLog.where(action: "employee_w9#applied", record_id: review.id).sole
        expect(audit.metadata).to include("tin_replaced" => true, "previous_tin_last4" => "1010",
          "tin_replacement_reason" => "Contractor corrected a typo")
        expect(audit.metadata.to_json).not_to include("899432020", "899-43-2020", "899431010")
      end
    end

    it "never puts a TIN in the email" do
      captured = nil
      allow(W9Notifications::InviteEmail).to receive(:delivery_ready?).and_return(true)
      allow(W9Notifications::InviteEmail).to receive(:deliver_message) { |_company, payload, **| captured = payload }
      W9Notifications::TinReplacedEmail.deliver(employee: contractor, review: instance_double(EmployeeW9ReviewRequest, id: 7))
      expect(captured.fetch(:text)).to include("does not include your taxpayer ID")
      expect(captured.to_json).not_to include("1010", "8994", "899-43")
    end
  end

  describe "test 19: an e-signed W-9 without signer evidence" do
    it "lets a client manager open and mark it invalid, but not apply it" do
      TenantScope.with_company(company.id) do
        enable_w9_digital!(company, admin)
        open_form_requests!
        review = sign_via_invite!(synthetic_w9_entries)

        expect(review.reviewable_by?(manager)).to be(true)
        expect(review.approvable_by?(manager)).to be(false)
        expect(W9ReviewDetails.new(review, actor: manager).detail).to include(can_review: true, can_apply: false,
          apply_blocked_reason: "Cornerstone will review this one.")
        expect { W9ReviewDecision.new(review_request: review, actor: manager).apply! }
          .to raise_error(W9ReviewDecision::AccessDenied, "Cornerstone will review this one.")
        expect(review.reload).to be_pending

        W9ReviewDecision.new(review_request: review, actor: manager).reject!(reason: "incomplete_or_illegible")
        expect(review.reload.status).to eq("rejected")
      end
    end
  end

  describe "IRS TIN match results (test 13)" do
    it "counts the newest result for the current name and TIN only, and never stores either" do
      TenantScope.with_company(company.id) do
        expect(TinMatchStatus.for(contractor)).to eq("not_checked")

        TinMatchStatus.record!(employee: contractor, actor: admin, result: "mismatch", source: "irs_interactive", checked_on: Date.new(2026, 6, 1))
        TinMatchStatus.record!(employee: contractor, actor: admin, result: "match", source: "irs_interactive", checked_on: Date.new(2026, 6, 2))
        expect(TinMatchStatus.for(contractor)).to eq("match")

        contractor.update!(last_name: "Renamed")
        expect(TinMatchStatus.for(contractor.reload)).to eq("not_checked")
        contractor.update!(last_name: "Synthetic")
        expect(TinMatchStatus.for(contractor.reload)).to eq("match")

        contractor.update!(ssn_encrypted: W9SpecHelpers::SYNTHETIC_SSN_NEW)
        expect(TinMatchStatus.for(contractor.reload)).to eq("not_checked")

        row = EmployeeTinMatchResult.where(employee_id: contractor.id).last
        expect(row.attributes.to_json).not_to include("899431010", "Synthetic")
        expect(AuditLog.where(action: "employee_tin_match#recorded").count).to eq(2)
      end
    end

    it "refuses a result for a worker with no TIN, and a future check date" do
      TenantScope.with_company(company.id) do
        no_tin = create(:employee, company: company, employment_type: "contractor", contractor_type: "individual",
          ssn_encrypted: "899-43-6060")
        no_tin.update_columns(ssn_encrypted: nil)
        expect(TinMatchStatus.for(no_tin.reload)).to eq("no_tin")
        expect { TinMatchStatus.record!(employee: no_tin, actor: admin, result: "match", source: "irs_interactive", checked_on: "2026-06-01") }
          .to raise_error(TinMatchStatus::Invalid, /no taxpayer ID/)
        expect { TinMatchStatus.record!(employee: contractor, actor: admin, result: "match", source: "irs_interactive", checked_on: (PayrollBusinessClock.today + 1).iso8601) }
          .to raise_error(TinMatchStatus::Invalid, /future/)
      end
    end

    it "keeps results append-only at the database" do
      TenantScope.with_company(company.id) do
        row = TinMatchStatus.record!(employee: contractor, actor: admin, result: "match", source: "irs_interactive", checked_on: "2026-06-01")
        expect { row.update!(result: "mismatch") }.to raise_error(ActiveRecord::ReadOnlyRecord)
        expect do
          ApplicationRecord.transaction(requires_new: true) { EmployeeTinMatchResult.where(id: row.id).update_all(result: "mismatch") }
        end.to raise_error(ActiveRecord::StatementInvalid, /append-only/)
        expect do
          ApplicationRecord.transaction(requires_new: true) { EmployeeTinMatchResult.where(id: row.id).delete_all }
        end.to raise_error(ActiveRecord::StatementInvalid, /append-only/)
        expect(row.reload.result).to eq("match")
      end
    end
  end
end
