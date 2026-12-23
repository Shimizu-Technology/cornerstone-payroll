# frozen_string_literal: true

require "rails_helper"

# Onboarding slice 3: W-9 Apply guards, IRS TIN match results, and the e-signed
# W-9 rule for client managers (spec v5 §8.1, acceptance tests 13 and 19).
RSpec.describe W9ApplyGuards do
  include W9SpecHelpers
  include ActiveJob::TestHelper
  include ActiveSupport::Testing::TimeHelpers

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

  def count_queries_on(table)
    count = 0
    callback = ->(*, payload) { count += 1 if payload[:sql].include?(table) && payload[:sql].start_with?("SELECT") }
    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { yield }
    count
  end

  def sign_via_invite!(entries, employee: contractor)
    ceremony = W9CeremonyVersion.where(status: "approved").first || create_approved_w9_ceremony!
    invite = W9InviteService.create!(company: company, employee: employee, actor: admin,
      recipient_email: employee.email, email_binding_confirmed: true).invite
    verified = verify_w9_code!(invite, send_w9_code!(invite))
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
          .to raise_error(W9ReviewDecision::Invalid, /Riley Other \(record #\d+\) already has this taxpayer ID at this company/)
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
          proposed_masked_tin: a_string_ending_with("2020"), on_file_version: a_string_matching(/\A[0-9a-f]{64}\z/))
        seen = detail[:tin_replacement][:on_file_version]

        allow(W9Notifications::TinReplacedEmail).to receive(:deliver).and_return(:sent)
        expect { W9ReviewDecision.new(review_request: review, actor: admin).apply!(tin_replacement: { confirmed: true, reason: "", on_file_version: seen }) }
          .to raise_error(W9ReviewDecision::Invalid, /ending 1010 with one ending 2020/)
        expect do
          W9ReviewDecision.new(review_request: review, actor: admin)
            .apply!(tin_replacement: { confirmed: true, reason: "New SSN 899-43-2020", on_file_version: seen })
        end.to raise_error(W9ReviewDecision::Invalid, /Remove taxpayer IDs/)
        expect do
          W9ReviewDecision.new(review_request: review, actor: admin).apply!(tin_replacement: { confirmed: true, reason: "Typo fixed" })
        end.to raise_error(W9ReviewDecision::Conflict, /changed after this review was opened/)
        expect(SendW9TinReplacedNoticeJob).not_to have_been_enqueued

        W9ReviewDecision.new(review_request: review, actor: admin)
          .apply!(tin_replacement: { confirmed: "true", reason: "Contractor corrected a typo", on_file_version: seen })
        expect(contractor.reload.ssn_digits).to eq("899432020")
        expect(SendW9TinReplacedNoticeJob).to have_been_enqueued.with(review.id).once
        expect(W9Notifications::TinReplacedEmail).not_to have_received(:deliver)

        audit = AuditLog.where(action: "employee_w9#applied", record_id: review.id).sole
        expect(audit.metadata).to include("tin_replaced" => true, "previous_tin_last4" => "1010",
          "tin_replacement_reason" => "Contractor corrected a typo", "tin_replaced_notice_to" => "jordan@example.test")
        expect(audit.metadata.to_json).not_to include("899432020", "899-43-2020", "899431010")
      end
      perform_enqueued_jobs(only: SendW9TinReplacedNoticeJob)
      expect(W9Notifications::TinReplacedEmail).to have_received(:deliver)
        .with(company: company, to: "jordan@example.test", review: kind_of(EmployeeW9ReviewRequest)).once
    end

    it "refuses a confirmation given for a TIN on file that changed since the review was opened" do
      TenantScope.with_company(company.id) do
        enable_w9_digital!(company, admin)
        review = sign_via_invite!(synthetic_w9_entries("tin" => W9SpecHelpers::SYNTHETIC_SSN_NEW))
        seen = W9ReviewDetails.new(review, actor: admin).detail.dig(:tin_replacement, :on_file_version)

        # Another staff member corrects the contractor's TIN while the review waits.
        contractor.update!(ssn_encrypted: "899-43-3030")
        expect do
          W9ReviewDecision.new(review_request: review, actor: admin)
            .apply!(tin_replacement: { confirmed: true, reason: "Contractor corrected a typo", on_file_version: seen })
        end.to raise_error(W9ReviewDecision::Conflict, /changed after this review was opened/)
        expect(contractor.reload.ssn_digits).to eq("899433030")
        expect(review.reload).to be_pending

        fresh = W9ReviewDetails.new(review, actor: admin).detail.dig(:tin_replacement, :on_file_version)
        expect(fresh).not_to eq(seen)
        W9ReviewDecision.new(review_request: review, actor: admin)
          .apply!(tin_replacement: { confirmed: true, reason: "Contractor corrected a typo", on_file_version: fresh })
        expect(contractor.reload.ssn_digits).to eq("899432020")
      end
    end

    it "keeps the contractor's notice owed until it is sent, retrying a failed or lost delivery" do
      allow(W9Notifications::TinReplacedEmail).to receive(:deliver).and_return(:failed, :sent)
      review = nil
      TenantScope.with_company(company.id) do
        enable_w9_digital!(company, admin)
        review = sign_via_invite!(synthetic_w9_entries("tin" => W9SpecHelpers::SYNTHETIC_SSN_NEW))
        seen = W9ReviewDetails.new(review, actor: admin).detail.dig(:tin_replacement, :on_file_version)
        W9ReviewDecision.new(review_request: review, actor: admin)
          .apply!(tin_replacement: { confirmed: true, reason: "Contractor corrected a typo", on_file_version: seen })
      end
      # The process stops before the job runs: the sweep still finds it, once
      # the job's grace window has passed.
      clear_enqueued_jobs
      notice = W9Notifications::TinReplacedNotice
      expect(notice.due_review_ids).to eq([])
      travel(notice::PENDING_GRACE + 1.second)
      expect(notice.due_review_ids).to eq([ review.id ])

      expect { notice.deliver_pending!(review.id) }.to raise_error(notice::DeliveryError)
      expect(notice.due_review_ids).to eq([]) # waits RETRY_AFTER before trying again
      travel(notice::RETRY_AFTER + 1.minute) do
        expect(notice.due_review_ids).to eq([ review.id ])
        expect(SendW9TinReplacedNoticeJob.perform_now).to eq(1)
        expect(notice.due_review_ids).to eq([])
        expect(notice.deliver_pending!(review.id)).to eq(:done)
      end
      travel_back
      expect(W9Notifications::TinReplacedEmail).to have_received(:deliver).twice
      outcomes = AuditLog.where(action: "employee_w9#tin_replaced_notice", record_id: review.id).order(:id)
      expect(outcomes.map { |row| row.metadata.values_at("outcome", "attempt") }).to eq([ [ "failed", 1 ], [ "sent", 2 ] ])
      expect(outcomes.map(&:metadata).to_json).not_to include("899432020", "jordan@example.test")
    end

    it "stops after the last attempt, and owes nothing for an Apply that replaced no TIN" do
      allow(W9Notifications::TinReplacedEmail).to receive(:deliver).and_return(:failed)
      review = nil
      TenantScope.with_company(company.id) do
        enable_w9_digital!(company, admin)
        review = sign_via_invite!(synthetic_w9_entries("tin" => W9SpecHelpers::SYNTHETIC_SSN_NEW))
        seen = W9ReviewDetails.new(review, actor: admin).detail.dig(:tin_replacement, :on_file_version)
        W9ReviewDecision.new(review_request: review, actor: admin)
          .apply!(tin_replacement: { confirmed: true, reason: "Contractor corrected a typo", on_file_version: seen })
      end
      notice = W9Notifications::TinReplacedNotice
      notice::MAX_ATTEMPTS.times do |attempt|
        travel((notice::RETRY_AFTER + 1.minute) * attempt) do
          expect { notice.deliver_pending!(review.id) }.to raise_error(notice::DeliveryError)
        end
      end
      travel((notice::RETRY_AFTER + 1.minute) * notice::MAX_ATTEMPTS) do
        expect(notice.due_review_ids).to eq([])
        expect(notice.deliver_pending!(review.id)).to eq(:gave_up)
      end

      other = create(:employee, company: company, employment_type: "contractor", contractor_type: "individual",
        first_name: "Jordan", last_name: "Synthetic", email: "casey@example.test", ssn_encrypted: "899-43-4040")
      TenantScope.with_company(company.id) do
        plain = sign_via_invite!(synthetic_w9_entries("tin" => "899-43-4040"), employee: other)
        W9ReviewDecision.new(review_request: plain, actor: admin).apply!
        expect(notice.deliver_pending!(plain.id)).to eq(:not_owed)
      end
    end

    it "never puts a TIN in the email" do
      captured = nil
      allow(W9Notifications::InviteEmail).to receive(:delivery_ready?).and_return(true)
      allow(W9Notifications::InviteEmail).to receive(:deliver_message) { |_company, payload, **| captured = payload }
      W9Notifications::TinReplacedEmail.deliver(company: company, to: contractor.email, review: instance_double(EmployeeW9ReviewRequest, id: 7))
      expect(captured.fetch(:text)).to include("does not include your taxpayer ID")
      expect(captured.to_json).not_to include("1010", "8994", "899-43")
    end
  end

  describe "the contractor's TIN-replaced notice" do
    let(:notice) { W9Notifications::TinReplacedNotice }

    def apply_replacement!
      review = nil
      TenantScope.with_company(company.id) do
        enable_w9_digital!(company, admin)
        review = sign_via_invite!(synthetic_w9_entries("tin" => W9SpecHelpers::SYNTHETIC_SSN_NEW))
        seen = W9ReviewDetails.new(review, actor: admin).detail.dig(:tin_replacement, :on_file_version)
        W9ReviewDecision.new(review_request: review, actor: admin)
          .apply!(tin_replacement: { confirmed: true, reason: "Contractor corrected a typo", on_file_version: seen })
      end
      review
    end

    def failures_for(review)
      AuditLog.where(action: notice::OUTCOME_ACTION, record_id: review.id).count { |row| row.metadata["outcome"] == "failed" }
    end

    it "retries once in the job, then leaves a longer outage to the sweep, which sends once the provider is back" do
      expect(notice::JOB_ATTEMPTS).to be < notice::MAX_ATTEMPTS
      allow(W9Notifications::TinReplacedEmail).to receive(:deliver).and_return(:failed, :failed, :failed, :failed, :sent)
      review = apply_replacement!

      # The job's two tries, seconds apart, both fail. It gives up quietly; the notice stays owed.
      expect { 2.times { perform_enqueued_jobs(only: SendW9TinReplacedNoticeJob) } }.not_to raise_error
      expect(failures_for(review)).to eq(notice::JOB_ATTEMPTS)
      expect(enqueued_jobs.count { |job| job[:job] == SendW9TinReplacedNoticeJob }).to eq(0)
      expect(notice.due_review_ids).to eq([])

      # The outage lasts two more sweeps; the third sweep after it sends.
      3.times do |index|
        travel(notice::RETRY_AFTER + 1.minute)
        expect(notice.due_review_ids).to eq([ review.id ])
        expect(SendW9TinReplacedNoticeJob.perform_now).to eq(index == 2 ? 1 : 0)
        expect(notice.due_review_ids).to eq([]) # never twice in one RETRY_AFTER
      end
      travel_back
      outcomes = AuditLog.where(action: notice::OUTCOME_ACTION, record_id: review.id).order(:id).map(&:metadata)
      expect(outcomes.map { |row| row.values_at("outcome", "attempt") })
        .to eq([ [ "failed", 1 ], [ "failed", 2 ], [ "failed", 3 ], [ "failed", 4 ], [ "sent", 5 ] ])
    end

    it "waits out the grace window before the sweep sends a notice its own job may still be sending" do
      allow(W9Notifications::TinReplacedEmail).to receive(:deliver).and_return(:sent)
      review = apply_replacement!
      clear_enqueued_jobs

      expect(notice.due_review_ids).to eq([])
      expect(notice.deliver_pending!(review.id, sweep: true)).to eq(:not_due)
      travel(notice::PENDING_GRACE - 10.seconds) { expect(notice.retry_due!).to eq(0) }
      expect(W9Notifications::TinReplacedEmail).not_to have_received(:deliver)

      travel(notice::PENDING_GRACE + 1.second) do
        expect(notice.due_review_ids).to eq([ review.id ])
        expect(notice.retry_due!).to eq(1)
      end
      expect(W9Notifications::TinReplacedEmail).to have_received(:deliver).once
    end

    it "skips a review another worker holds instead of waiting, and rechecks under the lock" do
      allow(W9Notifications::TinReplacedEmail).to receive(:deliver).and_return(:failed, :sent)
      review = apply_replacement!
      clear_enqueued_jobs
      travel(notice::PENDING_GRACE + 1.second)
      expect(notice.due_review_ids).to eq([ review.id ])

      # The review's own job fails just as the sweep reaches it: the job's lock
      # waits, the sweep's never does, and under its lock the sweep sees the
      # fresh failure and leaves the review for RETRY_AFTER.
      locks = []
      callback = lambda do |*, payload|
        sql = payload[:sql]
        locks << sql if sql.include?("employee_w9_review_requests") && sql.include?("FOR UPDATE")
      end
      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
        expect { notice.deliver_pending!(review.id) }.to raise_error(notice::DeliveryError)
        expect(notice.deliver_pending!(review.id, sweep: true)).to eq(:not_due)
      end
      expect(locks.first).not_to include("SKIP LOCKED")
      expect(locks.last).to include("FOR UPDATE SKIP LOCKED")

      # A review a worker holds (the SKIP LOCKED lookup returns nothing) is left alone.
      travel(notice::RETRY_AFTER + 1.minute)
      allow(EmployeeW9ReviewRequest).to receive(:lock).and_call_original
      allow(EmployeeW9ReviewRequest).to receive(:lock).with("FOR UPDATE SKIP LOCKED").and_return(EmployeeW9ReviewRequest.none)
      expect(notice.due_review_ids).to eq([ review.id ])
      expect(notice.retry_due!).to eq(0)
      expect(notice.deliver_pending!(review.id, sweep: true)).to eq(:busy)
      expect(W9Notifications::TinReplacedEmail).to have_received(:deliver).once

      # Released, the next sweep sends it.
      allow(EmployeeW9ReviewRequest).to receive(:lock).with("FOR UPDATE SKIP LOCKED").and_call_original
      expect(notice.retry_due!).to eq(1)
      expect(W9Notifications::TinReplacedEmail).to have_received(:deliver).twice
      travel_back
    end

    it "sends to the address on file at Apply, even if the email changes or is cleared afterwards" do
      allow(W9Notifications::TinReplacedEmail).to receive(:deliver).and_return(:failed, :sent)
      review = apply_replacement!
      clear_enqueued_jobs

      contractor.update_columns(email: "someone.else@example.test")
      expect { notice.deliver_pending!(review.id) }.to raise_error(notice::DeliveryError)
      contractor.update_columns(email: nil)
      travel(notice::RETRY_AFTER + 1.minute) { expect(notice.retry_due!).to eq(1) }

      expect(W9Notifications::TinReplacedEmail).to have_received(:deliver)
        .with(company: company, to: "jordan@example.test", review: kind_of(EmployeeW9ReviewRequest)).twice
    end

    it "skips, for manual outreach, an Apply from before the recipient was recorded, and one with no email" do
      allow(W9Notifications::TinReplacedEmail).to receive(:deliver).and_call_original
      review = apply_replacement!
      clear_enqueued_jobs
      applied = AuditLog.where(action: notice::APPLIED_ACTION, record_id: review.id).sole
      # An older row has no recipient key at all (audit rows are append-only, so stub the read).
      legacy = applied.metadata.except(notice::RECIPIENT_KEY)
      allow(notice).to receive(:applied_audit).and_wrap_original do |original, *args|
        original.call(*args).tap { |row| row&.metadata = legacy }
      end

      expect(notice.deliver_pending!(review.id)).to eq(:skipped)
      expect(W9Notifications::TinReplacedEmail).not_to have_received(:deliver)
      outcome = AuditLog.where(action: notice::OUTCOME_ACTION, record_id: review.id).sole
      expect(outcome.metadata).to include("outcome" => "skipped", "skip_reason" => "recipient_not_recorded")
      expect(notice.deliver_pending!(review.id)).to eq(:done)

      expect(W9Notifications::TinReplacedEmail.skip_reason(company, "")).to eq("no_email")
      expect(W9Notifications::TinReplacedEmail.skip_reason(company, "not-an-email")).to eq("invalid_email")
    end
  end

  describe "versions bound to the worker" do
    it "gives two contractors with the same TIN different versions, and changes with the TIN type" do
      twin = create(:employee, company: company, employment_type: "contractor", contractor_type: "individual",
        first_name: "Jordan", last_name: "Synthetic", email: "twin@example.test", ssn_encrypted: W9SpecHelpers::SYNTHETIC_SSN)
      TenantScope.with_company(company.id) do
        expect(W9ApplyGuards.on_file_version(twin)).to match(/\A[0-9a-f]{64}\z/)
        expect(W9ApplyGuards.on_file_version(twin)).not_to eq(W9ApplyGuards.on_file_version(contractor))
        expect(TinMatchStatus.subject_version(twin)).not_to eq(TinMatchStatus.subject_version(contractor))

        ssn_version = W9ApplyGuards.on_file_version(contractor)
        contractor.assign_attributes(contractor_type: "business", business_name: "Jordan Synthetic", contractor_ein: "89-9431010")
        expect(contractor.form_1099_tin).to eq(type: "EIN", digits: "899431010")
        expect(W9ApplyGuards.on_file_version(contractor)).not_to eq(ssn_version)
      end
    end
  end

  describe "when the TIN fingerprint key can't be read" do
    it "says so on the review, and Apply answers try-later instead of asking for a tick" do
      TenantScope.with_company(company.id) do
        enable_w9_digital!(company, admin)
        review = sign_via_invite!(synthetic_w9_entries("tin" => W9SpecHelpers::SYNTHETIC_SSN_NEW))
        allow(Rails.application.credentials).to receive(:[]).with(:W9_TIN_FINGERPRINT_KEY_V1).and_return(nil)

        detail = W9ReviewDetails.new(review, actor: admin).detail
        expect(detail).to include(tin_replacement: nil, tin_replacement_unavailable: true)
        expect { W9ReviewDecision.new(review_request: review, actor: admin).apply! }
          .to raise_error(W9ReviewDecision::Unavailable, /can't check the taxpayer ID right now.*Try again later/)
        expect(contractor.reload.ssn_digits).to eq("899431010")
        expect(review.reload).to be_pending

        # The W-9's key reads but the one for the TIN on file doesn't (a key
        # rotation): still try-later, never a request for a tick.
        stub_w9_fingerprint_key!
        allow(W9ApplyGuards).to receive(:on_file_version).and_raise(KeyError)
        expect { W9ReviewDecision.new(review_request: review, actor: admin).apply! }
          .to raise_error(W9ReviewDecision::Unavailable, /can't check the taxpayer ID on file right now/)
        expect(contractor.reload.ssn_digits).to eq("899431010")
        expect(review.reload).to be_pending
      end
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
    it "reports results it can't compare as unavailable, never as not checked" do
      TenantScope.with_company(company.id) do
        TinMatchStatus.record!(employee: contractor, subject_version: TinMatchStatus.subject_version(contractor), actor: admin,
          result: "mismatch", source: "irs_interactive", checked_on: Date.new(2026, 6, 1))
        unchecked = create(:employee, company: company, employment_type: "contractor", contractor_type: "individual",
          ssn_encrypted: "899-43-6161")
        allow(Rails.application.credentials).to receive(:[]).with(:W9_TIN_FINGERPRINT_KEY_V1).and_return(nil)

        expect(TinMatchStatus.for(contractor)).to eq("unavailable")
        expect(TinMatchStatus.for(unchecked)).to eq("not_checked")
        expect(TinMatchStatus::BLOCKING).to include("unavailable")
      end
    end

    it "reads every worker's status with one query, and none without a TIN" do
      TenantScope.with_company(company.id) do
        others = Array.new(3) do |index|
          create(:employee, company: company, employment_type: "contractor", contractor_type: "individual",
            ssn_encrypted: "899-43-70#{index}0")
        end
        TinMatchStatus.record!(employee: others.first, subject_version: TinMatchStatus.subject_version(others.first), actor: admin,
          result: "mismatch", source: "irs_interactive", checked_on: Date.new(2026, 6, 1))
        workers = [ contractor, *others ].map(&:reload)

        statuses = nil
        queries = count_queries_on("employee_tin_match_results") { statuses = TinMatchStatus.for_many(workers) }
        expect(queries).to eq(1)
        expect(statuses).to eq(workers.to_h { |worker| [ worker.id, worker == others.first ? "mismatch" : "not_checked" ] })

        workers.each { |worker| worker.ssn_encrypted = nil }
        expect(count_queries_on("employee_tin_match_results") { TinMatchStatus.for_many(workers) }).to eq(0)
      end
    end

    it "counts the newest result for the current name and TIN only, and never stores either" do
      TenantScope.with_company(company.id) do
        expect(TinMatchStatus.for(contractor)).to eq("not_checked")

        TinMatchStatus.record!(employee: contractor, subject_version: TinMatchStatus.subject_version(contractor), actor: admin, result: "mismatch", source: "irs_interactive", checked_on: Date.new(2026, 6, 1))
        TinMatchStatus.record!(employee: contractor, subject_version: TinMatchStatus.subject_version(contractor), actor: admin, result: "match", source: "irs_interactive", checked_on: Date.new(2026, 6, 2))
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
        expect { TinMatchStatus.record!(employee: no_tin, subject_version: TinMatchStatus.subject_version(no_tin), actor: admin, result: "match", source: "irs_interactive", checked_on: "2026-06-01") }
          .to raise_error(TinMatchStatus::Invalid, /no taxpayer ID/)
        expect { TinMatchStatus.record!(employee: contractor, subject_version: TinMatchStatus.subject_version(contractor), actor: admin, result: "match", source: "irs_interactive", checked_on: (PayrollBusinessClock.today + 1).iso8601) }
          .to raise_error(TinMatchStatus::Invalid, /future/)
      end
    end

    it "keeps results append-only at the database" do
      TenantScope.with_company(company.id) do
        row = TinMatchStatus.record!(employee: contractor, subject_version: TinMatchStatus.subject_version(contractor), actor: admin, result: "match", source: "irs_interactive", checked_on: "2026-06-01")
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
