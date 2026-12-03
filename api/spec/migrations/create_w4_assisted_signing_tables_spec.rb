# frozen_string_literal: true

require "rails_helper"

RSpec.describe "W4 assisted signing database constraints and triggers", type: :model do
  include W4ReviewSpecHelpers

  let(:company) { create(:company, demo: true) }
  let(:admin) { create(:user, role: :org_admin, organization: company.organization, company: company) }
  let(:employee) { create(:employee, company: company, ssn_encrypted: "900-43-2001") }
  let(:other_employee) { create(:employee, company: company, ssn_encrypted: "900-43-2002") }

  let(:assisted_ceremony) do
    W4CeremonyVersion.create!(
      company: company,
      ceremony_kind: "assisted_in_person",
      version: "assisted-test-1",
      text: W4AssistedSigning::DRAFT_TEXT,
      status: "draft"
    )
  end

  let(:self_service_ceremony) do
    W4CeremonyVersion.create!(
      company: company,
      ceremony_kind: "self_service",
      version: "self-test-1",
      text: W4EmployeeSigning::DRAFT_TEXT,
      status: "draft"
    )
  end

  def create_pending_session!(emp: employee, grant: SecureRandom.urlsafe_base64(24))
    now = Time.current
    EmployeeW4AssistedSession.create!(
      company: company,
      employee: emp,
      form_kind: "w4",
      form_year: 2026,
      assisted_by_user: admin,
      assisted_by_role: "cornerstone_staff",
      launch_grant_digest: Digest::SHA256.hexdigest(grant),
      launch_grant_expires_at: now + 2.minutes,
      assisted_id_type: "guam_driver_license",
      assisted_id_attested_at: now,
      manager_step_up_at: now,
      manager_auth_level: "second_factor",
      manager_clerk_session_id: "sess_test_123",
      manager_session_ref_sha256: Digest::SHA256.hexdigest("sess_test_123"),
      device_ip_address: "127.0.0.1",
      device_user_agent: "RSpec",
      status: "pending_handoff",
      started_at: now,
      expires_at: now + 30.minutes,
      visited_steps: {}
    )
  end

  def activate_session!(session, token: SecureRandom.urlsafe_base64(24), acknowledged: true)
    now = Time.current
    session.update!(
      status: "active",
      redemption_attempted_at: now,
      launch_grant_redeemed_at: now,
      handoff_locked_at: now,
      acknowledged_at: acknowledged ? now : nil,
      last_activity_at: now,
      idle_expires_at: now + 15.minutes,
      session_token_digest: Digest::SHA256.hexdigest(token),
      manager_clerk_session_id: nil
    )
    session
  end

  it "passes DatabaseIntegrity.verify!" do
    ApplicationRecord.with_connection do |connection|
      expect(DatabaseIntegrity.verify!(connection)).to be(true)
    end
  end

  it "enforces at most one open assisted session per worker" do
    create_pending_session!

    expect do
      create_pending_session!
    end.to raise_error(ActiveRecord::RecordNotUnique)
  end

  it "rejects invalid assisted_id_type and status values at the database layer" do
    session = create_pending_session!

    expect do
      ApplicationRecord.transaction(requires_new: true) do
        EmployeeW4AssistedSession.where(id: session.id).update_all(assisted_id_type: "library_card")
      end
    end.to raise_error(ActiveRecord::StatementInvalid)

    expect do
      ApplicationRecord.transaction(requires_new: true) do
        EmployeeW4AssistedSession.where(id: session.id).update_all(status: "bogus")
      end
    end.to raise_error(ActiveRecord::StatementInvalid)
  end

  it "blocks DELETE, TRUNCATE, launch-fact mutation, active-to-pending revert, and terminal mutation" do
    session = create_pending_session!

    expect do
      ApplicationRecord.transaction(requires_new: true) do
        ApplicationRecord.connection.execute("DELETE FROM employee_w4_assisted_sessions WHERE id = #{session.id}")
      end
    end.to raise_error(ActiveRecord::StatementInvalid, /Assisted W-4 sessions are retained/)

    expect do
      ApplicationRecord.transaction(requires_new: true) do
        ApplicationRecord.connection.execute("TRUNCATE employee_w4_assisted_sessions CASCADE")
      end
    end.to raise_error(ActiveRecord::StatementInvalid, /Assisted W-4 sessions are retained/)

    expect do
      ApplicationRecord.transaction(requires_new: true) do
        EmployeeW4AssistedSession.where(id: session.id).update_all(assisted_id_type: "us_passport")
      end
    end.to raise_error(ActiveRecord::StatementInvalid, /launch and attestation facts are immutable/)

    activate_session!(session)

    expect do
      ApplicationRecord.transaction(requires_new: true) do
        EmployeeW4AssistedSession.where(id: session.id).update_all(status: "pending_handoff")
      end
    end.to raise_error(ActiveRecord::StatementInvalid, /cannot revert to pending_handoff|handoff credentials/)

    expect do
      ApplicationRecord.transaction(requires_new: true) do
        EmployeeW4AssistedSession.where(id: session.id).update_all(acknowledged_at: nil)
      end
    end.to raise_error(ActiveRecord::StatementInvalid, /handoff credentials/)

    now = Time.current
    session.update!(status: "completed", reviewed_payload_sha256: "a" * 64, revoked_at: now, ended_at: now, end_reason: "signed")

    expect do
      ApplicationRecord.transaction(requires_new: true) do
        EmployeeW4AssistedSession.where(id: session.id).update_all(end_reason: "tampered")
      end
    end.to raise_error(ActiveRecord::StatementInvalid, /Completed or ended assisted W-4 sessions/)
  end

  it "enforces ceremony_kind match, same-worker FK, completed-session evidence match, and strict self-service vs assisted split on employee_w4_signatures" do
    session = activate_session!(create_pending_session!)
    now = Time.current

    payload = EmployeeW4Signature.canonical_payload(
      "first_name" => employee.first_name, "last_name" => employee.last_name,
      "address_line1" => "101 Sample St", "city" => "Agana", "state" => "GU", "zip" => "96910",
      "filing_status" => "single", "nonresident_alien" => false, "nra_notation" => false,
      "w4_step2_multiple_jobs" => false, "withholding_exempt" => false,
      "ssn_last4" => "2001", "ssn_fingerprint" => "a" * 64, "ssn_fingerprint_key_version" => 1
    )
    payload_digest = EmployeeW4Signature.digest_for(payload)
    session.update!(reviewed_payload_sha256: payload_digest)
    other_user = create(:user, role: :org_admin, organization: company.organization, company: company)

    base_attrs = {
      company_id: company.id,
      employee_id: employee.id,
      ceremony_version_id: assisted_ceremony.id,
      ceremony_digest: assisted_ceremony.digest,
      signing_mode: "assisted_in_person",
      auth_level: "assisted_in_person_id_check",
      assisted_session_id: session.id,
      assisted_by_user_id: admin.id,
      assisted_by_role: "cornerstone_staff",
      assisted_id_type: "guam_driver_license",
      assisted_id_attested_at: session.assisted_id_attested_at,
      assisted_handoff_at: session.handoff_locked_at,
      form_year: 2026,
      form_template_sha256: W4FormEdition.fetch(2026).template_sha256,
      payload: payload,
      payload_sha256: payload_digest,
      typed_name: "#{employee.first_name} #{employee.last_name}",
      ssn_matched_record: true,
      signed_at: now,
      received_on: PayrollBusinessClock.today,
      ip_address: "127.0.0.1",
      user_agent: "RSpec",
      session_ref_sha256: session.session_token_digest,
      visited_steps: { "identity" => now.iso8601 },
      pdf_storage_key: "signed_w4/company_#{company.id}/test.pdf",
      pdf_sha256: "c" * 64,
      renderer_version: W4OfficialPdf::VERSION
    }

    # Active (non-completed) session is rejected by both the DB trigger and the model.
    expect do
      ApplicationRecord.transaction(requires_new: true) do
        EmployeeW4Signature.insert!(base_attrs)
      end
    end.to raise_error(ActiveRecord::StatementInvalid, /does not match its completed session evidence/)

    stub_w4_fingerprint_key!
    model_payload = payload.merge("ssn_fingerprint" => W4SsnFingerprint.compute("900432001"))
    model_payload_digest = EmployeeW4Signature.digest_for(model_payload)
    session.update!(reviewed_payload_sha256: model_payload_digest)
    model_base = base_attrs.merge(payload: model_payload, payload_sha256: model_payload_digest)

    active_model_sig = EmployeeW4Signature.new(model_base)
    expect(active_model_sig).not_to be_valid
    expect(active_model_sig.errors[:assisted_session]).to include("must be a completed signed session")

    # Complete the session cleanly, then verify conflicting facilitator/handoff/payload evidence is rejected.
    session.update!(status: "completed", revoked_at: now, ended_at: now, end_reason: "signed")

    conflicting_variants = {
      assisted_by_user_id: other_user.id,
      assisted_by_role: "client_manager",
      assisted_id_type: "us_passport",
      assisted_id_attested_at: session.assisted_id_attested_at - 1.second,
      assisted_handoff_at: session.handoff_locked_at - 1.second,
      payload_sha256: "f" * 64,
      session_ref_sha256: "e" * 64
    }
    conflicting_variants.each do |field, bad_value|
      expect do
        ApplicationRecord.transaction(requires_new: true) do
          EmployeeW4Signature.insert!(model_base.merge(field => bad_value))
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /does not match its completed session evidence/),
        "Expected DB trigger to reject conflicting #{field}"

      next if field == :payload_sha256 # before_validation recomputes payload_sha256 from payload

      bad_model_sig = EmployeeW4Signature.new(model_base.merge(field => bad_value))
      expect(bad_model_sig).not_to be_valid, "Expected model validation to reject conflicting #{field}"
    end

    # Conflicting payload (different reviewed hash) is also rejected by the model.
    tampered_payload = model_payload.merge("filing_status" => "married")
    tampered_model_sig = EmployeeW4Signature.new(model_base.merge(payload: tampered_payload))
    expect(tampered_model_sig).not_to be_valid
    expect(tampered_model_sig.errors[:assisted_session]).to include("must match the signature's facilitator, handoff, and reviewed payload evidence")

    # Ceremony kind mismatch (assisted signature referencing self_service ceremony) is rejected by composite FK.
    expect do
      ApplicationRecord.transaction(requires_new: true) do
        EmployeeW4Signature.insert!(model_base.merge(ceremony_version_id: self_service_ceremony.id))
      end
    end.to raise_error(ActiveRecord::InvalidForeignKey)

    # Same-company wrong-worker assisted_session_id is rejected by composite same-worker FK.
    expect do
      ApplicationRecord.transaction(requires_new: true) do
        EmployeeW4Signature.insert!(model_base.merge(employee_id: other_employee.id))
      end
    end.to raise_error(ActiveRecord::InvalidForeignKey)

    # Mixing assisted_in_person with user_id / second_factor_verified_at is rejected by check constraint.
    expect do
      ApplicationRecord.transaction(requires_new: true) do
        EmployeeW4Signature.insert!(model_base.merge(user_id: admin.id, second_factor_verified_at: now))
      end
    end.to raise_error(ActiveRecord::StatementInvalid)

    # Assisted signatures must explicitly provide non-null assisted_by_role and assisted_id_type.
    expect do
      ApplicationRecord.transaction(requires_new: true) do
        EmployeeW4Signature.insert!(model_base.merge(assisted_by_role: nil))
      end
    end.to raise_error(ActiveRecord::StatementInvalid)

    expect do
      ApplicationRecord.transaction(requires_new: true) do
        EmployeeW4Signature.insert!(model_base.merge(assisted_id_type: nil))
      end
    end.to raise_error(ActiveRecord::StatementInvalid)

    # Valid assisted signature succeeds.
    expect do
      EmployeeW4Signature.insert!(model_base)
    end.not_to raise_error
  end

  it "rejects NULL terminal end_reason and invalid reviewed_payload_sha256 at the database layer" do
    pending_session = create_pending_session!

    # pending_handoff cannot carry reviewed_payload_sha256.
    expect do
      ApplicationRecord.transaction(requires_new: true) do
        EmployeeW4AssistedSession.where(id: pending_session.id).update_all(reviewed_payload_sha256: "a" * 64)
      end
    end.to raise_error(ActiveRecord::StatementInvalid)

    activate_session!(pending_session)

    # Non-hex reviewed_payload_sha256 is rejected.
    expect do
      ApplicationRecord.transaction(requires_new: true) do
        EmployeeW4AssistedSession.where(id: pending_session.id).update_all(reviewed_payload_sha256: "not-a-sha256")
      end
    end.to raise_error(ActiveRecord::StatementInvalid)

    # Terminal session with NULL end_reason is rejected.
    now = Time.current
    expect do
      ApplicationRecord.transaction(requires_new: true) do
        EmployeeW4AssistedSession.where(id: pending_session.id).update_all(
          status: "cancelled", revoked_at: now, ended_at: now, end_reason: nil
        )
      end
    end.to raise_error(ActiveRecord::StatementInvalid)

    # Unacknowledged active session cannot complete, but can expire with handoff_unacknowledged.
    pending_session.update!(status: "cancelled", revoked_at: now, ended_at: now, end_reason: "cancelled")
    unacked = activate_session!(create_pending_session!, acknowledged: false)
    expect do
      ApplicationRecord.transaction(requires_new: true) do
        EmployeeW4AssistedSession.where(id: unacked.id).update_all(
          status: "completed", reviewed_payload_sha256: "a" * 64, revoked_at: now, ended_at: now, end_reason: "signed"
        )
      end
    end.to raise_error(ActiveRecord::StatementInvalid)

    expect do
      unacked.update!(status: "expired", revoked_at: now, ended_at: now, end_reason: "handoff_unacknowledged")
    end.not_to raise_error
  end

  it "accepts assisted_esign on employee_w4_elections.receipt_method and rejects invalid values" do
    stub_w4_fingerprint_key!
    session = activate_session!(create_pending_session!)
    now = Time.current
    payload = EmployeeW4Signature.canonical_payload(
      "first_name" => employee.first_name, "last_name" => employee.last_name,
      "address_line1" => "101 Sample St", "city" => "Agana", "state" => "GU", "zip" => "96910",
      "filing_status" => "single", "nonresident_alien" => false, "nra_notation" => false,
      "w4_step2_multiple_jobs" => false, "withholding_exempt" => false,
      "ssn_last4" => "2001", "ssn_fingerprint" => W4SsnFingerprint.compute("900432001"), "ssn_fingerprint_key_version" => 1
    )
    session.update!(
      status: "completed",
      reviewed_payload_sha256: EmployeeW4Signature.digest_for(payload),
      revoked_at: now,
      ended_at: now,
      end_reason: "signed"
    )
    signature = EmployeeW4Signature.create!(
      company: company,
      employee: employee,
      ceremony_version: assisted_ceremony,
      signing_mode: "assisted_in_person",
      auth_level: "assisted_in_person_id_check",
      assisted_session: session,
      assisted_by_user: admin,
      assisted_by_role: "cornerstone_staff",
      assisted_id_type: "guam_driver_license",
      assisted_id_attested_at: session.assisted_id_attested_at,
      assisted_handoff_at: session.handoff_locked_at,
      form_year: 2026,
      form_template_sha256: W4FormEdition.fetch(2026).template_sha256,
      payload: payload,
      typed_name: "#{employee.first_name} #{employee.last_name}",
      ssn_matched_record: true,
      signed_at: now,
      received_on: PayrollBusinessClock.today,
      ip_address: "127.0.0.1",
      user_agent: "RSpec",
      session_ref_sha256: session.session_token_digest,
      visited_steps: { "identity" => now.iso8601 },
      pdf_storage_key: "signed_w4/company_#{company.id}/test-election.pdf",
      pdf_sha256: "c" * 64,
      renderer_version: W4OfficialPdf::VERSION
    )
    election = EmployeeW4Election.create!(
      company: company,
      employee: employee,
      employee_w4_signature: signature,
      received_on: PayrollBusinessClock.today,
      effective_on: PayrollBusinessClock.today,
      filing_status: "single",
      additional_withholding: 0,
      w4_form_version: "2026",
      source: "employee_esigned",
      receipt_method: "assisted_esign",
      reason: "Assisted W-4"
    )
    expect(election.receipt_method).to eq("assisted_esign")

    expect do
      ApplicationRecord.transaction(requires_new: true) do
        EmployeeW4Election.where(id: election.id).update_all(receipt_method: "invalid_method")
      end
    end.to raise_error(ActiveRecord::StatementInvalid)
  end
end
