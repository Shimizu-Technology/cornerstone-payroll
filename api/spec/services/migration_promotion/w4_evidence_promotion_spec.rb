# frozen_string_literal: true

require "rails_helper"

RSpec.describe "MigrationPromotion W-4 evidence preservation" do
  include W4ReviewSpecHelpers
  include EnforcedRlsHelpers

  before do
    ensure_verified_test_tax_years(2024, 2025, 2026)
    stub_w4_fingerprint_key!
  end

  let(:organization) { create(:organization) }
  let(:target_company) { create(:company, organization: organization, name: "Synthetic Clean Client") }
  let(:actor) { create(:user, company: target_company, organization: organization, role: "admin") }
  let(:reviewer) { create(:user, company: target_company, organization: organization, role: "admin") }
  let(:source_batch) do
    create(
      :historical_import_batch,
      company: target_company,
      status: "locked",
      importer_version: "synthetic-test-importer"
    )
  end
  let(:rehearsal) do
    create(
      :company,
      organization: organization,
      name: "Synthetic Migration Rehearsal",
      payroll_environment: "migration_rehearsal",
      test_workspace_purpose: "migration_rehearsal",
      migration_source_company: target_company,
      migration_source_batch: source_batch,
      migration_rehearsal_status: "ready"
    )
  end
  let!(:target_employee) do
    create(
      :employee,
      company: target_company,
      department: create(:department, company: target_company),
      first_name: "Ana",
      last_name: "Santos",
      ssn_encrypted: "900-41-1111",
      address_line1: "100 Marine Corps Dr",
      city: "Tamuning",
      state: "GU",
      zip: "96913",
      pay_rate: 20
    )
  end
  let!(:source_employee) do
    create(
      :employee,
      company: rehearsal,
      department: create(:department, company: rehearsal),
      test_workspace_source_employee: target_employee,
      first_name: "Ana",
      last_name: "Santos",
      ssn_encrypted: "900-41-1111",
      address_line1: "100 Marine Corps Dr",
      city: "Tamuning",
      state: "GU",
      zip: "96913",
      pay_rate: 22
    )
  end
  let!(:second_target_employee) do
    create(
      :employee,
      company: target_company,
      department: target_employee.department,
      first_name: "Ben",
      last_name: "Cruz",
      ssn_encrypted: "900-41-2222",
      address_line1: "200 Chalan San Antonio",
      city: "Tamuning",
      state: "GU",
      zip: "96913",
      pay_rate: 18
    )
  end
  let!(:second_source_employee) do
    create(
      :employee,
      company: rehearsal,
      department: source_employee.department,
      test_workspace_source_employee: second_target_employee,
      first_name: "Ben",
      last_name: "Cruz",
      ssn_encrypted: "900-41-2222",
      address_line1: "200 Chalan San Antonio",
      city: "Tamuning",
      state: "GU",
      zip: "96913",
      pay_rate: 19
    )
  end
  let!(:first_source_period) do
    create_source_period(
      start_date: Date.new(2026, 8, 24),
      end_date: Date.new(2026, 9, 6),
      pay_date: Date.new(2026, 9, 10),
      status: "calculated",
      items: [ [ source_employee, 1_200, 960 ], [ second_source_employee, 900, 750 ] ]
    )
  end
  let!(:second_source_period) do
    create_source_period(
      start_date: Date.new(2026, 9, 7),
      end_date: Date.new(2026, 9, 20),
      pay_date: Date.new(2026, 9, 24),
      status: "approved",
      items: [ [ source_employee, 1_200, 960 ], [ second_source_employee, 900, 750 ] ]
    )
  end
  let!(:backup) do
    create(
      :company,
      organization: organization,
      name: "Synthetic Backup",
      payroll_environment: "migration_rehearsal",
      test_workspace_purpose: "backup_snapshot",
      migration_source_company: target_company,
      migration_source_batch: source_batch,
      migration_rehearsal_status: "ready",
      test_workspace_sealed_at: Time.current,
      test_workspace_manifest: {
        "promotion_source_rehearsal_id" => rehearsal.id,
        "source_fingerprint" => MigrationPromotion::TargetFingerprint.call(target_company)
      }
    )
  end

  let(:storage) { R2StorageService.new }
  let(:created_storage_keys) { [] }

  after do
    created_storage_keys.each do |key|
      storage.delete(key)
    rescue StandardError
      nil
    end
  end

  def create_source_period(start_date:, end_date:, pay_date:, status:, items:)
    period = create(
      :pay_period,
      company: rehearsal,
      start_date: start_date,
      end_date: end_date,
      pay_date: pay_date,
      status: status
    )
    items.each do |employee, gross_pay, net_pay|
      create(
        :payroll_item,
        pay_period: period,
        employee: employee,
        pay_rate: employee.pay_rate,
        gross_pay: gross_pay,
        net_pay: net_pay,
        withholding_tax: gross_pay - net_pay,
        hours_worked: 80
      )
    end
    period
  end

  def refresh_backup!
    backup.update_columns(
      test_workspace_manifest: backup.test_workspace_manifest.merge(
        "source_fingerprint" => MigrationPromotion::TargetFingerprint.call(target_company)
      )
    )
  end

  def upload_bytes!(key, bytes, content_type:)
    storage.upload_immutable_private(key, bytes, content_type: content_type)
    created_storage_keys << key
    key
  end

  def build_assisted_w4_bundle!(employee:, ceremony:, signed_on:, filing_status: "married", additional_withholding: 25)
    signed_at = Time.iso8601("#{signed_on}T09:30:00+10:00")
    entries = {
      "first_name" => employee.first_name,
      "last_name" => employee.last_name,
      "address_line1" => employee.address_line1,
      "city" => employee.city,
      "state" => employee.state,
      "zip" => employee.zip,
      "ssn_last4" => employee.ssn_last_four,
      "ssn_fingerprint" => W4SsnFingerprint.compute(employee.ssn_encrypted),
      "ssn_fingerprint_key_version" => 1,
      "filing_status" => filing_status,
      "w4_step2_multiple_jobs" => false,
      "additional_withholding" => additional_withholding
    }
    canonical = EmployeeW4Signature.canonical_payload(entries)
    payload_sha256 = EmployeeW4Signature.digest_for(canonical)
    grant_digest = Digest::SHA256.hexdigest("synthetic-grant-#{SecureRandom.hex(12)}")
    token_digest = Digest::SHA256.hexdigest("synthetic-token-#{SecureRandom.hex(12)}")
    attested_at = signed_at - 5.minutes
    handoff_at = signed_at - 3.minutes

    session = EmployeeW4AssistedSession.create!(
      company: employee.company,
      employee: employee,
      form_kind: "w4",
      form_year: 2026,
      assisted_by_user: actor,
      assisted_by_role: "cornerstone_staff",
      launch_grant_digest: grant_digest,
      launch_grant_expires_at: attested_at + 2.minutes,
      redemption_attempted_at: handoff_at,
      launch_grant_redeemed_at: handoff_at,
      session_token_digest: token_digest,
      assisted_id_type: "guam_driver_license",
      assisted_id_attested_at: attested_at,
      manager_step_up_at: attested_at - 1.minute,
      manager_auth_level: "second_factor",
      manager_session_ref_sha256: Digest::SHA256.hexdigest("synthetic-mgr-sess-#{SecureRandom.hex(8)}"),
      device_ip_address: "192.0.2.50",
      device_user_agent: "Synthetic Kiosk Browser",
      status: "completed",
      started_at: attested_at,
      handoff_locked_at: handoff_at,
      acknowledged_at: handoff_at + 5.seconds,
      last_activity_at: signed_at - 10.seconds,
      idle_expires_at: signed_at + 15.minutes,
      expires_at: attested_at + 30.minutes,
      revoked_at: signed_at,
      ended_at: signed_at,
      end_reason: "signed",
      visited_steps: { "identity" => handoff_at.iso8601, "review" => (signed_at - 30.seconds).iso8601 },
      reviewed_payload_sha256: payload_sha256,
      ssn_last4: employee.ssn_last_four,
      ssn_fingerprint: entries["ssn_fingerprint"],
      ssn_fingerprint_key_version: 1,
      ssn_checked_at: handoff_at + 15.seconds
    )

    pdf_bytes = "%PDF-1.4\n%synthetic-w4-#{SecureRandom.hex(8)}\n%%EOF\n"
    pdf_key = upload_bytes!(
      StagingStoragePolicy.new_key("signed_w4/company_#{employee.company_id}/#{SecureRandom.uuid}.pdf"),
      pdf_bytes,
      content_type: "application/pdf"
    )

    signature = EmployeeW4Signature.create!(
      company: employee.company,
      employee: employee,
      ceremony_version: ceremony,
      signing_mode: "assisted_in_person",
      auth_level: "assisted_in_person_id_check",
      assisted_session: session,
      assisted_by_user: actor,
      assisted_by_role: "cornerstone_staff",
      assisted_id_type: "guam_driver_license",
      assisted_id_attested_at: attested_at,
      assisted_handoff_at: handoff_at,
      form_year: 2026,
      form_template_sha256: W4FormEdition.fetch(2026).template_sha256,
      payload: canonical,
      ssn_matched_record: true,
      typed_name: employee.full_name,
      signed_at: signed_at,
      received_on: signed_at.in_time_zone("Guam").to_date,
      ip_address: "192.0.2.50",
      user_agent: "Synthetic Kiosk Browser",
      session_ref_sha256: token_digest,
      visited_steps: session.visited_steps,
      pdf_storage_key: pdf_key,
      pdf_sha256: Digest::SHA256.hexdigest(pdf_bytes),
      renderer_version: W4OfficialPdf::VERSION
    )

    [ session, signature, pdf_bytes ]
  end

  def create_w4_upload!(employee:, bytes:, filename:, election: nil, request: nil, replaces: nil, received_on: Date.new(2026, 8, 1))
    key = upload_bytes!(
      StagingStoragePolicy.new_key("signed_forms/company_#{employee.company_id}/w4/2026/08/#{SecureRandom.uuid}.pdf"),
      bytes,
      content_type: "application/pdf"
    )
    EmployeeSignedFormUpload.create!(
      company: employee.company,
      employee: employee,
      uploaded_by: actor,
      form_kind: "w4",
      employee_w4_election: election,
      employee_change_request: request,
      replaces_upload: replaces,
      received_on: received_on,
      form_year: 2026,
      linked_to_legacy_source: election ? election.source.in?(EmployeeSignedFormUpload::LEGACY_PAPER_W4_SOURCES) : false,
      legibility_confirmed_at: Time.current,
      original_filename: filename,
      content_type: "application/pdf",
      byte_size: bytes.bytesize,
      sha256: Digest::SHA256.hexdigest(bytes),
      storage_key: key,
      scan_status: "not_scanned"
    )
  end

  def apply_promotion!(dispositions: nil)
    MigrationPromotion::Apply.new(
      rehearsal: rehearsal,
      actor: actor,
      acknowledgement: MigrationPromotion::Apply::ACKNOWLEDGEMENT,
      payment_dispositions: dispositions || {
        first_source_period.id => "record_only",
        second_source_period.id => "process_in_cornerstone"
      },
      storage: storage
    ).call
  end

  it "promotes the full W-4 evidence trail intact, linked, verifiable, and passing DatabaseIntegrity.verify!" do
    # 1. Ceremony versions: one shared identical version (reused on target) and one new version.
    shared_ceremony = W4CeremonyVersion.create!(
      company: target_company,
      ceremony_kind: "assisted_in_person",
      version: "assisted-v1",
      text: "Synthetic assisted W-4 ceremony v1",
      status: "draft"
    )
    rehearsal_shared_ceremony = W4CeremonyVersion.create!(
      company: rehearsal,
      ceremony_kind: "assisted_in_person",
      version: "assisted-v1",
      text: "Synthetic assisted W-4 ceremony v1",
      status: "draft"
    )
    rehearsal_new_ceremony = W4CeremonyVersion.create!(
      company: rehearsal,
      ceremony_kind: "assisted_in_person",
      version: "assisted-v2",
      text: "Synthetic assisted W-4 ceremony v2",
      status: "approved",
      approved_at: Time.iso8601("2026-07-01T10:00:00Z"),
      approval_reference: "COUNSEL-2026-01"
    )

    # 2. Employee 1: paper election + paper correction (corrects_election_id) + replacement upload chain,
    #    assisted e-sign #1 with original SSN (900-41-1111), then SSN correction (retaining 900-41-1111 in
    #    employee_tax_id_history!), then assisted e-sign #2 with new SSN (900-41-9999) + superseded/approved requests,
    #    plus a cancelled assisted session and a pending paper W-4 request with an attached scan.
    paper_base = source_employee.employee_w4_elections.create!(
      company: rehearsal,
      created_by: actor,
      effective_on: Date.new(2026, 2, 1),
      filing_status: "single",
      w4_form_version: 2026,
      w4_signed_on: Date.new(2026, 2, 1),
      received_on: Date.new(2026, 2, 1),
      receipt_method: "paper",
      source: "paper",
      reason: "Initial paper W-4"
    )
    paper_correction = source_employee.employee_w4_elections.create!(
      company: rehearsal,
      created_by: actor,
      effective_on: Date.new(2026, 2, 1),
      filing_status: "single",
      additional_withholding: 10,
      w4_form_version: 2026,
      w4_signed_on: Date.new(2026, 2, 1),
      received_on: Date.new(2026, 2, 1),
      receipt_method: "paper",
      source: "paper",
      corrects_election: paper_base,
      reason: "Data-entry correction to paper W-4"
    )
    scan1_bytes = "%PDF-1.4\n%scan-1\n%%EOF\n"
    scan2_bytes = "%PDF-1.4\n%scan-2-clearer\n%%EOF\n"
    upload1 = create_w4_upload!(employee: source_employee, election: paper_correction, bytes: scan1_bytes, filename: "w4-scan-1.pdf")
    upload2 = create_w4_upload!(employee: source_employee, election: paper_correction, replaces: upload1, bytes: scan2_bytes, filename: "w4-scan-2.pdf")

    # Assisted e-sign #1 with original SSN (900-41-1111)
    session1, sig1, pdf1_bytes = build_assisted_w4_bundle!(
      employee: source_employee,
      ceremony: rehearsal_shared_ceremony,
      signed_on: "2026-08-15",
      filing_status: "married",
      additional_withholding: 15
    )
    req1 = EmployeeChangeRequest.create!(
      company: rehearsal,
      employee: source_employee,
      requested_by: actor,
      request_kind: "w4",
      status: :superseded,
      reviewed_by: reviewer,
      reviewed_at: Time.iso8601("2026-08-20T12:00:00Z"),
      employee_w4_signature: sig1,
      proposed_changes: sig1.election_attributes,
      original_values: { "election_id" => paper_correction.id, "election_history_through_id" => paper_correction.id }
    )

    # Correct employee's SSN in rehearsal -> triggers EmployeeTaxIdHistory.retain_replaced_ssn! for 900-41-1111!
    source_employee.update!(ssn_encrypted: "900-41-9999")

    # Cancelled assisted session (audit trail)
    cancelled_at = Time.iso8601("2026-08-22T09:00:00+10:00")
    cancelled_session = EmployeeW4AssistedSession.create!(
      company: rehearsal,
      employee: source_employee,
      form_kind: "w4",
      form_year: 2026,
      assisted_by_user: actor,
      assisted_by_role: "cornerstone_staff",
      launch_grant_digest: Digest::SHA256.hexdigest("cancelled-grant-#{SecureRandom.hex(8)}"),
      launch_grant_expires_at: cancelled_at + 2.minutes,
      assisted_id_type: "us_passport",
      assisted_id_attested_at: cancelled_at,
      manager_step_up_at: cancelled_at - 1.minute,
      manager_auth_level: "second_factor",
      manager_session_ref_sha256: Digest::SHA256.hexdigest("cancelled-mgr-#{SecureRandom.hex(8)}"),
      device_ip_address: "192.0.2.51",
      device_user_agent: "Synthetic Kiosk Browser",
      status: "cancelled",
      started_at: cancelled_at,
      expires_at: cancelled_at + 30.minutes,
      revoked_at: cancelled_at + 30.seconds,
      ended_at: cancelled_at + 30.seconds,
      end_reason: "cancelled",
      visited_steps: {}
    )

    # Assisted e-sign #2 with new SSN (900-41-9999) superseding req1, approved and applied!
    session2, sig2, pdf2_bytes = build_assisted_w4_bundle!(
      employee: source_employee,
      ceremony: rehearsal_new_ceremony,
      signed_on: "2026-08-25",
      filing_status: "married",
      additional_withholding: 40
    )
    req2 = EmployeeChangeRequest.create!(
      company: rehearsal,
      employee: source_employee,
      requested_by: actor,
      request_kind: "w4",
      status: :approved,
      reviewed_by: reviewer,
      reviewed_at: Time.iso8601("2026-08-26T10:00:00Z"),
      employee_w4_signature: sig2,
      supersedes_w4_request: req1,
      proposed_changes: sig2.election_attributes,
      original_values: { "election_id" => paper_correction.id, "election_history_through_id" => paper_correction.id }
    )
    esigned_election = source_employee.employee_w4_elections.create!(
      company: rehearsal,
      created_by: reviewer,
      effective_on: Date.new(2026, 9, 1),
      filing_status: "married",
      additional_withholding: 40,
      w4_form_version: 2026,
      w4_signed_on: Date.new(2026, 8, 25),
      received_on: Date.new(2026, 8, 25),
      receipt_method: "assisted_esign",
      source: "employee_esigned",
      employee_w4_signature: sig2,
      employee_change_request: req2,
      reason: "Applied assisted e-signed W-4"
    )

    # Pending paper W-4 request with attached scan (referencing esigned_election in original_values)
    pending_paper_req = EmployeeChangeRequest.create!(
      company: rehearsal,
      employee: source_employee,
      requested_by: actor,
      request_kind: "w4",
      status: :pending,
      proposed_changes: {
        "filing_status" => "single",
        "w4_form_version" => 2026,
        "w4_signed_on" => "2026-09-25",
        "received_on" => "2026-09-25",
        "receipt_method" => "paper"
      },
      original_values: { "election_id" => esigned_election.id, "election_history_through_id" => esigned_election.id }
    )
    pending_scan_bytes = "%PDF-1.4\n%pending-paper-scan\n%%EOF\n"
    pending_upload = create_w4_upload!(
      employee: source_employee,
      request: pending_paper_req,
      bytes: pending_scan_bytes,
      filename: "pending-paper-w4.pdf",
      received_on: Date.new(2026, 9, 25)
    )

    # Record esigned_election in both payroll items' tax_rule_snapshot
    [ first_source_period, second_source_period ].each do |period|
      item = period.payroll_items.find_by!(employee: source_employee)
      item.update_columns(tax_rule_snapshot: { "w4" => { "election_id" => esigned_election.id, "election_source" => "employee_esigned" } })
    end

    # 3. Employee 2: withholding letter (lock-in + correction via corrects_letter_id + agency_lock_in election)
    #    plus release letter + agency_release election.
    lock_in_orig = EmployeeWithholdingLetter.create!(
      company: rehearsal,
      employee: second_source_employee,
      recorded_by: actor,
      agency: "drt",
      letter_type: "lock_in",
      letter_date: Date.new(2026, 7, 1),
      received_on: Date.new(2026, 7, 3),
      begin_on: Date.new(2026, 9, 1),
      effective_on: Date.new(2026, 9, 1),
      filing_status: "single",
      adjustments: {},
      outcome: "election_appended",
      reference: "DRT-LOCK-001"
    )
    lock_in_corrected = EmployeeWithholdingLetter.create!(
      company: rehearsal,
      employee: second_source_employee,
      recorded_by: actor,
      agency: "drt",
      letter_type: "lock_in",
      letter_date: Date.new(2026, 7, 1),
      received_on: Date.new(2026, 7, 3),
      begin_on: Date.new(2026, 9, 1),
      effective_on: Date.new(2026, 9, 1),
      filing_status: "single",
      adjustments: { "additional_withholding" => 0 },
      outcome: "election_appended",
      reference: "DRT-LOCK-001-CORR",
      corrects_letter: lock_in_orig
    )
    lock_in_election = second_source_employee.employee_w4_elections.create!(
      company: rehearsal,
      created_by: actor,
      effective_on: Date.new(2026, 9, 1),
      filing_status: "single",
      w4_form_version: 2026,
      received_on: Date.new(2026, 7, 3),
      receipt_method: "agency_letter",
      source: "agency_lock_in",
      employee_withholding_letter: lock_in_corrected,
      reason: "DRT lock-in letter"
    )
    release_letter = EmployeeWithholdingLetter.create!(
      company: rehearsal,
      employee: second_source_employee,
      recorded_by: actor,
      agency: "drt",
      letter_type: "release",
      letter_date: Date.new(2026, 9, 15),
      received_on: Date.new(2026, 9, 16),
      begin_on: Date.new(2026, 10, 1),
      effective_on: Date.new(2026, 10, 1),
      outcome: "election_appended",
      reference: "DRT-REL-001"
    )
    second_source_employee.employee_w4_elections.create!(
      company: rehearsal,
      created_by: actor,
      effective_on: Date.new(2026, 10, 1),
      filing_status: "single",
      w4_form_version: 2026,
      received_on: Date.new(2026, 9, 16),
      receipt_method: "agency_letter",
      source: "agency_release",
      employee_withholding_letter: release_letter,
      reason: "DRT lock-in release"
    )
    [ first_source_period, second_source_period ].each do |period|
      item = period.payroll_items.find_by!(employee: second_source_employee)
      item.update_columns(tax_rule_snapshot: { "w4" => { "election_id" => lock_in_election.id, "election_source" => "agency_lock_in" } })
    end

    refresh_backup!

    # Promote!
    historical, unpaid = apply_promotion!

    # Track promoted storage keys for test cleanup
    EmployeeW4Signature.where(company_id: target_company.id).pluck(:pdf_storage_key).each { |k| created_storage_keys << k }
    EmployeeSignedFormUpload.where(company_id: target_company.id).pluck(:storage_key).each { |k| created_storage_keys << k }

    # Verify DatabaseIntegrity!
    expect(DatabaseIntegrity.verify!).to be(true)

    # Verify ceremony versions: shared reused, v2 copied
    target_ceremonies = W4CeremonyVersion.where(company_id: target_company.id).order(:version).to_a
    expect(target_ceremonies.map(&:version)).to eq(%w[assisted-v1 assisted-v2])
    expect(target_ceremonies.first.id).to eq(shared_ceremony.id)
    expect(target_ceremonies.second).to have_attributes(
      digest: rehearsal_new_ceremony.digest,
      status: "approved",
      approval_reference: "COUNSEL-2026-01"
    )

    # Verify assisted sessions copied with exact digests
    target_sessions = EmployeeW4AssistedSession.where(company_id: target_company.id, employee_id: target_employee.id).order(:id).to_a
    expect(target_sessions.size).to eq(3)
    expect(target_sessions.map(&:launch_grant_digest)).to eq([
      session1.launch_grant_digest, cancelled_session.launch_grant_digest, session2.launch_grant_digest
    ])
    expect(target_sessions.map(&:session_token_digest)).to eq([
      session1.session_token_digest, nil, session2.session_token_digest
    ])

    # Verify signatures copied, linked, with distinct R2 keys and verified bytes
    target_sigs = EmployeeW4Signature.where(company_id: target_company.id, employee_id: target_employee.id).order(:id).to_a
    expect(target_sigs.size).to eq(2)
    promoted_sig1, promoted_sig2 = target_sigs
    expect(promoted_sig1).to have_attributes(
      ceremony_version_id: shared_ceremony.id,
      assisted_session_id: target_sessions[0].id,
      payload_sha256: sig1.payload_sha256,
      session_ref_sha256: sig1.session_ref_sha256,
      pdf_sha256: sig1.pdf_sha256
    )
    expect(promoted_sig1.pdf_storage_key).not_to eq(sig1.pdf_storage_key)
    expect(storage.download(promoted_sig1.pdf_storage_key)).to eq(pdf1_bytes)
    expect(promoted_sig2).to have_attributes(
      ceremony_version_id: target_ceremonies.second.id,
      assisted_session_id: target_sessions[2].id,
      payload_sha256: sig2.payload_sha256,
      session_ref_sha256: sig2.session_ref_sha256,
      pdf_sha256: sig2.pdf_sha256
    )
    expect(storage.download(promoted_sig2.pdf_storage_key)).to eq(pdf2_bytes)

    # Verify W-4 change requests copied, linked, supersession chain and original_values remapped
    target_reqs = EmployeeChangeRequest.w4.where(company_id: target_company.id, employee_id: target_employee.id).order(:id).to_a
    expect(target_reqs.size).to eq(3)
    promoted_req1, promoted_req2, promoted_pending = target_reqs
    expect(promoted_req1).to have_attributes(status: "superseded", employee_w4_signature_id: promoted_sig1.id)
    expect(promoted_req2).to have_attributes(
      status: "approved",
      employee_w4_signature_id: promoted_sig2.id,
      supersedes_w4_request_id: promoted_req1.id
    )

    # Verify elections preserved source and all 4 links!
    target_elections = target_employee.employee_w4_elections.reload.order(:id).to_a
    expect(target_elections.size).to eq(3)
    promoted_paper_base, promoted_paper_corr, promoted_esigned = target_elections
    expect(promoted_paper_corr).to have_attributes(
      source: "paper",
      receipt_method: "paper",
      corrects_election_id: promoted_paper_base.id
    )
    expect(promoted_esigned).to have_attributes(
      source: "employee_esigned",
      receipt_method: "assisted_esign",
      employee_w4_signature_id: promoted_sig2.id,
      employee_change_request_id: promoted_req2.id
    )
    expect(promoted_req1.original_values["election_id"]).to eq(promoted_paper_corr.id)
    expect(promoted_pending.original_values["election_id"]).to eq(promoted_esigned.id)
    expect(promoted_pending.original_values["election_history_through_id"]).to eq(promoted_esigned.id)

    # Verify payroll item snapshots point to promoted elections and pass readiness check!
    [ historical, unpaid ].each do |period|
      expect(period.payroll_items.find_by!(employee: target_employee).tax_rule_snapshot.dig("w4", "election_id")).to eq(promoted_esigned.id)
    end
    expect { EmployeeDocumentReadiness.require_payroll_ready!(unpaid) }.not_to raise_error

    # Verify W-4 signed form uploads copied with replacement chain and verified bytes
    target_uploads = EmployeeSignedFormUpload.where(company_id: target_company.id, employee_id: target_employee.id).order(:id).to_a
    expect(target_uploads.size).to eq(3)
    promoted_up1, promoted_up2, promoted_pending_up = target_uploads
    expect(promoted_up1).to have_attributes(employee_w4_election_id: promoted_paper_corr.id, sha256: upload1.sha256)
    expect(promoted_up2).to have_attributes(
      employee_w4_election_id: promoted_paper_corr.id,
      replaces_upload_id: promoted_up1.id,
      sha256: upload2.sha256
    )
    expect(promoted_pending_up).to have_attributes(employee_change_request_id: promoted_pending.id, sha256: pending_upload.sha256)
    expect(storage.download(promoted_up1.storage_key)).to eq(scan1_bytes)
    expect(storage.download(promoted_up2.storage_key)).to eq(scan2_bytes)
    expect(storage.download(promoted_pending_up.storage_key)).to eq(pending_scan_bytes)
    expect([ promoted_up1.storage_key, promoted_up2.storage_key, promoted_pending_up.storage_key ]).not_to include(
      upload1.storage_key, upload2.storage_key, pending_upload.storage_key
    )

    # Verify withholding letters & agency elections for Employee 2
    target_letters = EmployeeWithholdingLetter.where(company_id: target_company.id, employee_id: second_target_employee.id).order(:id).to_a
    expect(target_letters.size).to eq(3)
    promoted_lock_orig, promoted_lock_corr, promoted_release = target_letters
    expect(promoted_lock_corr.corrects_letter_id).to eq(promoted_lock_orig.id)
    second_elections = second_target_employee.employee_w4_elections.reload.order(:id).to_a
    expect(second_elections.map(&:source)).to eq(%w[agency_lock_in agency_release])
    expect(second_elections.first.employee_withholding_letter_id).to eq(promoted_lock_corr.id)
    expect(second_elections.second.employee_withholding_letter_id).to eq(promoted_release.id)
    [ historical, unpaid ].each do |period|
      expect(period.payroll_items.find_by!(employee: second_target_employee).tax_rule_snapshot.dig("w4", "election_id")).to eq(second_elections.first.id)
    end

    # Verify W4EvidenceCopy#masked! and #agency! work on the promoted live company,
    # including full-SSN reproduction for promoted_req1 via copied employee_tax_id_history!
    enable_w4_review!(target_company, actor)
    expect(W4EvidenceCopy.new(request: promoted_req2, actor: actor).masked!).to eq(pdf2_bytes)
    expect(W4EvidenceCopy.new(request: promoted_req1, actor: actor).masked!).to eq(pdf1_bytes)
    agency_pdf_for_replaced_ssn = W4EvidenceCopy.new(request: promoted_req1, actor: actor).agency!
    expect(agency_pdf_for_replaced_ssn).to start_with("%PDF-")
    expect(
      EmployeeTaxIdHistory.w4_ssn_matches_history?(
        employee: target_employee,
        ssn_last4: "1111",
        fingerprint: W4SsnFingerprint.compute("900-41-1111"),
        version: 1
      )
    ).to be(true)

    # Verify rehearsal evidence remained completely intact and sealed
    expect(EmployeeW4Signature.where(company_id: rehearsal.id).count).to eq(2)
    expect(EmployeeW4AssistedSession.where(company_id: rehearsal.id).count).to eq(3)
    expect(EmployeeWithholdingLetter.where(company_id: rehearsal.id).count).to eq(3)
    expect(EmployeeSignedFormUpload.where(company_id: rehearsal.id).count).to eq(3)

    # Verify original created_at timestamps are preserved on copied requests and uploads (not shifted to promotion time)
    expect(promoted_req2.created_at.to_i).to eq(req2.created_at.to_i)
    expect(promoted_up1.created_at.to_i).to eq(upload1.created_at.to_i)
  end

  it "remaps comparison_grid retained_election_id, payroll_floor withholding_letter_id, and fresh paycheck_input_fingerprint" do
    allow($stdout).to receive(:puts)
    load Rails.root.join("db/seeds/tax_configs.rb")
    retained_election = source_employee.employee_w4_elections.create!(
      company: rehearsal,
      created_by: actor,
      effective_on: Date.new(2026, 2, 1),
      filing_status: "single",
      additional_withholding: 50,
      w4_form_version: 2026,
      w4_signed_on: Date.new(2026, 2, 1),
      received_on: Date.new(2026, 2, 1),
      receipt_method: "paper",
      source: "paper",
      reason: "High withholding W-4"
    )
    kept_letter = EmployeeWithholdingLetter.create!(
      company: rehearsal,
      employee: source_employee,
      recorded_by: actor,
      agency: "irs",
      letter_type: "lock_in",
      letter_date: Date.new(2026, 7, 1),
      received_on: Date.new(2026, 7, 5),
      begin_on: Date.new(2026, 9, 5),
      effective_on: Date.new(2026, 9, 5),
      filing_status: "single",
      adjustments: {},
      outcome: "current_w4_kept",
      reference: "IRS-2800C-KEPT",
      comparison_grid: { "result" => "more", "retained_election_id" => retained_election.id }
    )
    # Employee 2 has a kept lock-in whose floor governs on pay_date (no higher W-4 exists),
    # producing a derived payroll_floor (election_id: nil, withholding_letter_id: letter.id).
    floor_letter = EmployeeWithholdingLetter.create!(
      company: rehearsal,
      employee: second_source_employee,
      recorded_by: actor,
      agency: "irs",
      letter_type: "lock_in",
      letter_date: Date.new(2026, 7, 1),
      received_on: Date.new(2026, 7, 5),
      begin_on: Date.new(2026, 9, 5),
      effective_on: Date.new(2026, 9, 5),
      filing_status: "single",
      adjustments: { "additional_withholding" => "25.0" },
      outcome: "current_w4_kept",
      reference: "IRS-2800C-FLOOR"
    )
    second_item = second_source_period.payroll_items.find_by!(employee: second_source_employee)
    recorded_w4 = PayrollCalculator.for(second_source_employee, second_item).send(:employee_w4_snapshot)
    expect(recorded_w4.dig("w4", "election_id")).to be_nil
    expect(recorded_w4.dig("w4", "withholding_letter_id")).to eq(floor_letter.id)
    fresh_fingerprint = PayrollCalculationContext.paycheck_input_fingerprint(
      employee: second_source_employee,
      pay_period: second_source_period
    )
    second_item.update_columns(
      tax_rule_snapshot: second_item.tax_rule_snapshot.merge(recorded_w4),
      calculation_context_snapshot: {
        "paycheck_input_fingerprint" => fresh_fingerprint,
        "item_payment_delivery_method" => second_item.effective_payment_delivery_method,
        "employee_payment_default_at_calculation" => second_source_employee.payment_delivery_method.presence || "paper_check"
      }
    )
    refresh_backup!

    _historical, unpaid = apply_promotion!

    promoted_kept = EmployeeWithholdingLetter.where(company_id: target_company.id, employee_id: target_employee.id).sole
    promoted_retained = target_employee.employee_w4_elections.reload.sole
    expect(promoted_kept.comparison_grid.fetch("retained_election_id")).to eq(promoted_retained.id)
    expect(promoted_kept.comparison_grid.fetch("retained_election_id")).not_to eq(retained_election.id)

    promoted_floor_letter = EmployeeWithholdingLetter.where(company_id: target_company.id, employee_id: second_target_employee.id).sole
    promoted_item = unpaid.payroll_items.find_by!(employee: second_target_employee)
    expect(promoted_item.tax_rule_snapshot.dig("w4", "election_id")).to be_nil
    expect(promoted_item.tax_rule_snapshot.dig("w4", "withholding_letter_id")).to eq(promoted_floor_letter.id)
    expect(promoted_item.calculation_context_snapshot.fetch("paycheck_input_fingerprint")).to eq(
      PayrollCalculationContext.paycheck_input_fingerprint(employee: second_target_employee, pay_period: unpaid)
    )
    expect(PayrollReadinessPolicy.stale_calculation_employees_for(unpaid, stage: :approve)).to be_empty
    expect { EmployeeDocumentReadiness.require_payroll_ready!(unpaid) }.not_to raise_error
  end

  it "does not translate paycheck_input_fingerprint when live-only retirement year inputs differ from rehearsal" do
    # Live employee has a 2026 retirement year input that rehearsal does NOT have; it survives promotion.
    second_target_employee.employee_retirement_year_inputs.create!(
      company: target_company,
      created_by: actor,
      tax_year: 2026,
      external_traditional_deferrals: 5_000,
      opening_balances_verified: true,
      source_reference: "Prior employer W-2",
      reason: "Live-only external deferrals"
    )
    second_item = second_source_period.payroll_items.find_by!(employee: second_source_employee)
    rehearsal_fingerprint = PayrollCalculationContext.paycheck_input_fingerprint(
      employee: second_source_employee,
      pay_period: second_source_period
    )
    second_item.update_columns(
      calculation_context_snapshot: {
        "paycheck_input_fingerprint" => rehearsal_fingerprint,
        "item_payment_delivery_method" => second_item.effective_payment_delivery_method,
        "employee_payment_default_at_calculation" => second_source_employee.payment_delivery_method.presence || "paper_check"
      }
    )
    refresh_backup!

    _historical, unpaid = apply_promotion!
    promoted_item = unpaid.payroll_items.find_by!(employee: second_target_employee)
    expect(promoted_item.calculation_context_snapshot.fetch("paycheck_input_fingerprint")).to eq(rehearsal_fingerprint)
    expect(PayrollReadinessPolicy.stale_calculation_employees_for(unpaid, stage: :approve).map { |row| row[:employee_id] })
      .to include(second_target_employee.id)
  end

  it "refuses promotion when a >12-month rehire expires a lock-in before a promoted pay date and exposes a clean-client election" do
    # Live clean client has an extra married election from June that rehearsal does NOT have.
    target_employee.employee_w4_elections.create!(
      company: target_company,
      created_by: actor,
      effective_on: Date.new(2026, 6, 1),
      filing_status: "married",
      w4_form_version: 2026,
      w4_signed_on: Date.new(2026, 6, 1),
      source: "staff",
      reason: "Live-only married W-4"
    )
    # Rehearsal has a single election from Feb, a lock-in from Aug 1 (which masks the June
    # clean-client election on first pay date Sep 10), and a >12-month separation+rehire on
    # Sep 15 (which expires the lock-in before second pay date Sep 24, unmasking June on live!).
    source_employee.employee_w4_elections.create!(
      company: rehearsal,
      created_by: actor,
      effective_on: Date.new(2026, 2, 1),
      filing_status: "single",
      w4_form_version: 2026,
      w4_signed_on: Date.new(2026, 2, 1),
      source: "staff",
      reason: "Rehearsal single W-4"
    )
    EmployeeWithholdingLetter.create!(
      company: rehearsal,
      employee: source_employee,
      recorded_by: actor,
      agency: "drt",
      letter_type: "lock_in",
      letter_date: Date.new(2026, 7, 1),
      received_on: Date.new(2026, 7, 2),
      begin_on: Date.new(2026, 8, 1),
      effective_on: Date.new(2026, 8, 1),
      filing_status: "single",
      adjustments: {},
      outcome: "current_w4_kept",
      reference: "DRT-LOCK-MASK"
    )
    EmployeeStatusEvent.create!(
      company: rehearsal,
      employee: source_employee,
      event_type: "terminated",
      previous_status: "active",
      resulting_status: "terminated",
      source: "operator",
      effective_date: Date.new(2025, 1, 1)
    )
    EmployeeStatusEvent.create!(
      company: rehearsal,
      employee: source_employee,
      event_type: "reactivated",
      previous_status: "terminated",
      resulting_status: "active",
      source: "operator",
      effective_date: Date.new(2026, 9, 15)
    )
    refresh_backup!

    expect { apply_promotion! }.to raise_error(ArgumentError, /clean-client W-4 election would still govern payroll paid on 2026-09-15/)
  end

  it "preserves a pending request's election_history_through_id baseline when reusing an older live system_exempt_lapse" do
    # Live already has the 2026 lapse (with a low ID created before promotion).
    existing_lapse = target_employee.employee_w4_elections.create!(
      company: target_company,
      created_by: actor,
      effective_on: Date.new(2026, 2, 17),
      filing_status: "single",
      w4_form_version: 2026,
      receipt_method: "system",
      source: "system_exempt_lapse",
      reason: "2025 exempt claim lapsed"
    )
    # Rehearsal has an earlier election AND the same 2026 lapse, followed by a pending W-4 request
    # whose election_history_through_id pointed at the rehearsal lapse.
    prior_paper = source_employee.employee_w4_elections.create!(
      company: rehearsal,
      created_by: actor,
      effective_on: Date.new(2026, 3, 1),
      filing_status: "married",
      w4_form_version: 2026,
      w4_signed_on: Date.new(2026, 3, 1),
      received_on: Date.new(2026, 3, 1),
      receipt_method: "paper",
      source: "paper",
      reason: "Post-lapse paper W-4"
    )
    rehearsal_lapse = source_employee.employee_w4_elections.create!(
      company: rehearsal,
      created_by: actor,
      effective_on: Date.new(2026, 2, 17),
      filing_status: "single",
      w4_form_version: 2026,
      receipt_method: "system",
      source: "system_exempt_lapse",
      reason: "2025 exempt claim lapsed"
    )
    EmployeeChangeRequest.create!(
      company: rehearsal,
      employee: source_employee,
      requested_by: actor,
      request_kind: "w4",
      status: :pending,
      proposed_changes: {
        "filing_status" => "single",
        "w4_form_version" => 2026,
        "w4_signed_on" => "2026-09-20",
        "received_on" => "2026-09-20",
        "receipt_method" => "paper"
      },
      original_values: {
        "election_id" => prior_paper.id,
        "election_history_through_id" => rehearsal_lapse.id
      }
    )
    refresh_backup!

    expect { apply_promotion! }.not_to raise_error
    promoted_req = EmployeeChangeRequest.w4.pending.find_by!(company: target_company, employee: target_employee)
    promoted_paper = target_employee.employee_w4_elections.find_by!(source: "paper")
    expect(promoted_paper.id).to be > existing_lapse.id
    expect(promoted_req.original_values["election_history_through_id"]).to eq(promoted_paper.id)
    expect(W4ReviewDecision.new(promoted_req).original_election_on(Date.new(2026, 9, 24))).to eq(promoted_paper)
  end

  it "excludes a reused older live lapse from original_election_on when the rehearsal lapse was appended after the pending request" do
    existing_lapse = target_employee.employee_w4_elections.create!(
      company: target_company,
      created_by: actor,
      effective_on: Date.new(2026, 2, 17),
      filing_status: "single",
      w4_form_version: 2026,
      receipt_method: "system",
      source: "system_exempt_lapse",
      reason: "2025 exempt claim lapsed"
    )
    prior_paper = source_employee.employee_w4_elections.create!(
      company: rehearsal,
      created_by: actor,
      effective_on: Date.new(2026, 2, 1),
      filing_status: "married",
      w4_form_version: 2026,
      w4_signed_on: Date.new(2026, 2, 1),
      received_on: Date.new(2026, 2, 1),
      receipt_method: "paper",
      source: "paper",
      reason: "Earlier paper W-4"
    )
    # Pending request was submitted when only prior_paper existed; rehearsal_lapse arrived AFTER submission.
    EmployeeChangeRequest.create!(
      company: rehearsal,
      employee: source_employee,
      requested_by: actor,
      request_kind: "w4",
      status: :pending,
      proposed_changes: {
        "filing_status" => "head_of_household",
        "w4_form_version" => 2026,
        "w4_signed_on" => "2026-02-10",
        "received_on" => "2026-02-10",
        "receipt_method" => "paper"
      },
      original_values: {
        "election_id" => prior_paper.id,
        "election_history_through_id" => prior_paper.id
      }
    )
    source_employee.employee_w4_elections.create!(
      company: rehearsal,
      created_by: actor,
      effective_on: Date.new(2026, 2, 17),
      filing_status: "single",
      w4_form_version: 2026,
      receipt_method: "system",
      source: "system_exempt_lapse",
      reason: "2025 exempt claim lapsed"
    )
    refresh_backup!

    expect { apply_promotion! }.not_to raise_error
    promoted_req = EmployeeChangeRequest.w4.pending.find_by!(company: target_company, employee: target_employee)
    promoted_paper = target_employee.employee_w4_elections.find_by!(source: "paper")
    expect(existing_lapse.id).to be < promoted_paper.id
    expect(promoted_req.original_values["election_history_ids"]).to eq([ promoted_paper.id ])
    expect(W4ReviewDecision.new(promoted_req).original_election_on(Date.new(2026, 9, 24))).to eq(promoted_paper)
    expect(target_employee.w4_election_on(Date.new(2026, 9, 24))).to eq(existing_lapse)
  end

  it "preserves source precedence order in original_election_on when a reused older live lapse ties a copied election on effective_on" do
    existing_lapse = target_employee.employee_w4_elections.create!(
      company: target_company,
      created_by: actor,
      effective_on: Date.new(2026, 2, 16),
      filing_status: "single",
      w4_form_version: 2026,
      receipt_method: "system",
      source: "system_exempt_lapse",
      reason: "2025 exempt claim lapsed",
      created_at: Time.zone.parse("2026-02-16 08:00:00Z")
    )
    same_day_paper = source_employee.employee_w4_elections.create!(
      company: rehearsal,
      created_by: actor,
      effective_on: Date.new(2026, 2, 16),
      filing_status: "married",
      w4_form_version: 2026,
      w4_signed_on: Date.new(2026, 2, 16),
      received_on: Date.new(2026, 2, 16),
      receipt_method: "paper",
      source: "paper",
      reason: "Same-day paper W-4 before lapse",
      created_at: Time.zone.parse("2026-02-16 09:00:00Z")
    )
    rehearsal_lapse = source_employee.employee_w4_elections.create!(
      company: rehearsal,
      created_by: actor,
      effective_on: Date.new(2026, 2, 16),
      filing_status: "single",
      w4_form_version: 2026,
      receipt_method: "system",
      source: "system_exempt_lapse",
      reason: "2025 exempt claim lapsed",
      created_at: Time.zone.parse("2026-02-16 10:00:00Z")
    )
    EmployeeChangeRequest.create!(
      company: rehearsal,
      employee: source_employee,
      requested_by: actor,
      request_kind: "w4",
      status: :pending,
      proposed_changes: {
        "filing_status" => "head_of_household",
        "w4_form_version" => 2026,
        "w4_signed_on" => "2026-02-16",
        "received_on" => "2026-02-16",
        "receipt_method" => "paper"
      },
      original_values: {
        "election_id" => rehearsal_lapse.id,
        "election_history_through_id" => rehearsal_lapse.id
      }
    )
    # Later election governs on promoted pay dates (2026-09-10 / 2026-09-24), so the 2026-02-16 tie predates promotion.
    source_employee.employee_w4_elections.create!(
      company: rehearsal,
      created_by: actor,
      effective_on: Date.new(2026, 5, 1),
      filing_status: "single",
      additional_withholding: 15,
      w4_form_version: 2026,
      w4_signed_on: Date.new(2026, 5, 1),
      received_on: Date.new(2026, 5, 1),
      receipt_method: "paper",
      source: "paper",
      reason: "Later W-4 governing promoted pay dates"
    )
    refresh_backup!

    expect { apply_promotion! }.not_to raise_error
    promoted_req = EmployeeChangeRequest.w4.pending.find_by!(company: target_company, employee: target_employee)
    promoted_same_day = target_employee.employee_w4_elections.find_by!(effective_on: Date.new(2026, 2, 16), source: "paper")
    expect(existing_lapse.id).to be < promoted_same_day.id
    expect(promoted_req.original_values["election_history_ids"]).to eq([ existing_lapse.id, promoted_same_day.id ])
    expect(W4ReviewDecision.new(promoted_req).original_election_on(Date.new(2026, 2, 16))).to eq(existing_lapse)
    expect(W4ReviewDecision.new(promoted_req).original_election_on(Date.new(2026, 9, 24))).to eq(existing_lapse)
  end

  it "reuses an identical same-year system_exempt_lapse and refuses a conflicting one" do
    existing_lapse = target_employee.employee_w4_elections.create!(
      company: target_company,
      created_by: actor,
      effective_on: Date.new(2026, 2, 17),
      filing_status: "single",
      w4_form_version: 2026,
      receipt_method: "system",
      source: "system_exempt_lapse",
      reason: "2025 exempt claim lapsed"
    )
    source_employee.employee_w4_elections.create!(
      company: rehearsal,
      created_by: actor,
      effective_on: Date.new(2026, 2, 17),
      filing_status: "single",
      w4_form_version: 2026,
      receipt_method: "system",
      source: "system_exempt_lapse",
      reason: "2025 exempt claim lapsed"
    )
    refresh_backup!

    expect { apply_promotion! }.not_to raise_error
    expect(target_employee.employee_w4_elections.where(source: "system_exempt_lapse").sole).to eq(existing_lapse)
  end

  it "refuses promotion when a same-year system_exempt_lapse has a different effective date on live" do
    target_employee.employee_w4_elections.create!(
      company: target_company,
      created_by: actor,
      effective_on: Date.new(2026, 2, 16),
      filing_status: "single",
      w4_form_version: 2026,
      receipt_method: "system",
      source: "system_exempt_lapse",
      reason: "2025 exempt claim lapsed"
    )
    source_employee.employee_w4_elections.create!(
      company: rehearsal,
      created_by: actor,
      effective_on: Date.new(2026, 2, 17),
      filing_status: "single",
      w4_form_version: 2026,
      receipt_method: "system",
      source: "system_exempt_lapse",
      reason: "2025 exempt claim lapsed"
    )
    refresh_backup!

    expect { apply_promotion! }.to raise_error(ArgumentError, /already has a different 2026 exempt-lapse W-4 election/)
  end

  describe "self-service W-4 signatures via W4EvidencePromoter" do
    let(:demo_source) { create(:company, organization: organization, demo: true, name: "Synthetic Demo Source") }
    let!(:demo_employee) do
      create(
        :employee,
        company: demo_source,
        first_name: "Ana",
        last_name: "Santos",
        ssn_encrypted: "900-41-1111",
        address_line1: "100 Marine Corps Dr",
        city: "Tamuning",
        state: "GU",
        zip: "96913"
      )
    end
    let(:signer_user) { create(:user, company: target_company, organization: organization, role: :portal_employee) }
    let!(:demo_link) { EmployeeAccountLink.create!(company: demo_source, employee: demo_employee, user: signer_user, status: "active") }
    let!(:demo_ceremony) { W4CeremonyVersion.create!(company: demo_source, version: "self-v1", text: "Synthetic self ceremony") }
    let!(:demo_pdf_bytes) { "%PDF-1.4\n%self-service-pdf\n%%EOF\n" }
    let!(:demo_sig) do
      key = upload_bytes!(
        StagingStoragePolicy.new_key("signed_w4/company_#{demo_source.id}/#{SecureRandom.uuid}.pdf"),
        demo_pdf_bytes,
        content_type: "application/pdf"
      )
      synthetic_w4_signature!(
        employee: demo_employee,
        user: signer_user,
        link: demo_link,
        ceremony: demo_ceremony,
        signed_on: "2026-08-10",
        pdf_storage_key: key,
        pdf_sha256: Digest::SHA256.hexdigest(demo_pdf_bytes)
      )
    end
    let!(:demo_req) do
      EmployeeChangeRequest.create!(
        company: demo_source,
        employee: demo_employee,
        requested_by: signer_user,
        requested_by_link: demo_link,
        request_kind: "w4",
        status: :approved,
        reviewed_by: reviewer,
        reviewed_at: Time.current,
        employee_w4_signature: demo_sig,
        proposed_changes: demo_sig.election_attributes,
        original_values: {}
      )
    end
    let!(:demo_election) do
      demo_employee.employee_w4_elections.create!(
        company: demo_source,
        created_by: reviewer,
        effective_on: Date.new(2026, 8, 15),
        filing_status: "married",
        w4_step2_multiple_jobs: true,
        additional_withholding: 25,
        w4_form_version: 2026,
        w4_signed_on: Date.new(2026, 8, 10),
        received_on: Date.new(2026, 8, 10),
        receipt_method: "employee_esign",
        source: "employee_esigned",
        employee_w4_signature: demo_sig,
        employee_change_request: demo_req,
        reason: "Applied self-service W-4"
      )
    end

    it "refuses promotion when no matching live EmployeeAccountLink exists" do
      promoter = MigrationPromotion::W4EvidencePromoter.new(
        rehearsal: demo_source,
        target_company: target_company,
        employee_map: { demo_employee.id => target_employee },
        storage: storage
      )
      expect(promoter.blockers).to include(/without a matching live employee account link/)
      expect { promoter.promote!(uploaded_keys: []) }.to raise_error(ArgumentError, /without a matching live employee account link/)
    end

    it "remaps self-service signatures, requests, and elections when a matching live EmployeeAccountLink exists" do
      target_link = EmployeeAccountLink.create!(company: target_company, employee: target_employee, user: signer_user, status: "active")
      uploaded = []
      promoter = MigrationPromotion::W4EvidencePromoter.new(
        rehearsal: demo_source,
        target_company: target_company,
        employee_map: { demo_employee.id => target_employee },
        storage: storage
      )
      maps = promoter.promote!(uploaded_keys: uploaded)
      created_storage_keys.concat(uploaded)

      promoted_sig = maps.fetch(:w4_signatures).fetch(demo_sig.id)
      promoted_req = maps.fetch(:w4_change_requests).fetch(demo_req.id)
      promoted_election = maps.fetch(:w4_elections).fetch(demo_election.id)

      expect(promoted_sig).to have_attributes(
        company_id: target_company.id,
        employee_id: target_employee.id,
        employee_account_link_id: target_link.id,
        user_id: signer_user.id,
        signing_mode: "self_service"
      )
      expect(promoted_req).to have_attributes(
        requested_by_link_id: target_link.id,
        employee_w4_signature_id: promoted_sig.id
      )
      expect(promoted_election).to have_attributes(
        source: "employee_esigned",
        receipt_method: "employee_esign",
        employee_w4_signature_id: promoted_sig.id,
        employee_change_request_id: promoted_req.id
      )
      expect(storage.download(promoted_sig.pdf_storage_key)).to eq(demo_pdf_bytes)
    end
  end

  describe "fail-closed blockers and rollback cleanup" do
    it "refuses promotion when an assisted W-4 session is still open" do
      now = Time.current
      EmployeeW4AssistedSession.create!(
        company: rehearsal,
        employee: source_employee,
        form_kind: "w4",
        form_year: 2026,
        assisted_by_user: actor,
        assisted_by_role: "cornerstone_staff",
        launch_grant_digest: Digest::SHA256.hexdigest("open-grant-#{SecureRandom.hex(8)}"),
        launch_grant_expires_at: now + 2.minutes,
        assisted_id_type: "guam_driver_license",
        assisted_id_attested_at: now,
        manager_step_up_at: now,
        manager_auth_level: "second_factor",
        manager_session_ref_sha256: Digest::SHA256.hexdigest("open-mgr-#{SecureRandom.hex(8)}"),
        device_ip_address: "192.0.2.52",
        device_user_agent: "Synthetic Kiosk Browser",
        status: "pending_handoff",
        started_at: now,
        expires_at: now + 30.minutes,
        visited_steps: {}
      )
      refresh_backup!

      preview = MigrationPromotion::Preview.new(rehearsal: rehearsal).call
      expect(preview[:ready_to_apply]).to be(false)
      expect(preview[:blockers]).to include(/open assisted W-4 signing sessions/)
      expect { apply_promotion! }.to raise_error(ArgumentError, /open assisted W-4 signing sessions/)
    end

    it "refuses promotion when w4_ceremony_versions conflicts with an existing live version" do
      W4CeremonyVersion.create!(company: target_company, ceremony_kind: "assisted_in_person", version: "v1", text: "Live wording")
      W4CeremonyVersion.create!(company: rehearsal, ceremony_kind: "assisted_in_person", version: "v1", text: "Different rehearsal wording")
      refresh_backup!

      expect { apply_promotion! }.to raise_error(ArgumentError, /conflicts with an existing ceremony version/)
    end

    it "refuses promotion when both rehearsal and live have a pending W-4 request for the same employee" do
      attrs = {
        requested_by: actor,
        request_kind: "w4",
        status: :pending,
        proposed_changes: { "filing_status" => "single", "w4_form_version" => 2026, "w4_signed_on" => "2026-08-01", "received_on" => "2026-08-01" },
        original_values: {}
      }
      EmployeeChangeRequest.create!(attrs.merge(company: target_company, employee: target_employee))
      EmployeeChangeRequest.create!(attrs.merge(company: rehearsal, employee: source_employee))
      refresh_backup!

      expect { apply_promotion! }.to raise_error(ArgumentError, /pending W-4 change request in both/)
    end

    it "refuses promotion when rehearsal contains Digital W-9 evidence (explicitly scoped out)" do
      contractor = create(:employee, company: rehearsal, employment_type: "contractor", first_name: "Carl", last_name: "Vendor")
      EmployeeW9Invite.create!(
        company: rehearsal,
        employee: contractor,
        invited_by: actor,
        recipient_email: "contractor.synthetic@example.test",
        email_binding_confirmed_at: Time.current,
        email_binding_confirmed_by: actor,
        token_digest: Digest::SHA256.hexdigest("w9-token-#{SecureRandom.hex(8)}"),
        expires_at: 7.days.from_now
      )
      refresh_backup!

      preview = MigrationPromotion::Preview.new(rehearsal: rehearsal).call
      expect(preview[:ready_to_apply]).to be(false)
      expect(preview[:blockers]).to include(/Digital W-9 evidence/)
      expect { apply_promotion! }.to raise_error(ArgumentError, /Digital W-9 evidence/)
    end

    it "refuses promotion when rehearsal contains signed Form I-9 scans (explicitly scoped out)" do
      i9 = EmployeeI9Record.create!(company: rehearsal, employee: source_employee)
      i9_bytes = "%PDF-1.4\n%i9-scan\n%%EOF\n"
      key = upload_bytes!(
        StagingStoragePolicy.new_key("signed_forms/company_#{rehearsal.id}/i9/2026/08/#{SecureRandom.uuid}.pdf"),
        i9_bytes,
        content_type: "application/pdf"
      )
      EmployeeSignedFormUpload.create!(
        company: rehearsal,
        employee: source_employee,
        uploaded_by: actor,
        form_kind: "i9",
        employee_i9_record: i9,
        received_on: Date.new(2026, 8, 1),
        legibility_confirmed_at: Time.current,
        original_filename: "i9-scan.pdf",
        content_type: "application/pdf",
        byte_size: i9_bytes.bytesize,
        sha256: Digest::SHA256.hexdigest(i9_bytes),
        storage_key: key,
        scan_status: "not_scanned"
      )
      refresh_backup!

      expect { apply_promotion! }.to raise_error(ArgumentError, /paper Form I-9 records or scans/)
    end

    it "refuses promotion when rehearsal contains a completed paper Form I-9 record without scans" do
      EmployeeI9Record.create!(
        company: rehearsal,
        employee: source_employee,
        form_choice: "new_form",
        first_work_day: Date.new(2026, 8, 1),
        section1_completed_on: Date.new(2026, 8, 1),
        section1_completed_by_name: source_employee.full_name
      )
      refresh_backup!

      expect { apply_promotion! }.to raise_error(ArgumentError, /paper Form I-9 records or scans/)
    end

    it "refuses promotion when a mapped live contractor has an applied Digital W-9 whose tax profile differs from rehearsal" do
      live_contractor = create(
        :employee,
        company: target_company,
        employment_type: "contractor",
        contractor_type: "business",
        business_name: "Pacific Services LLC",
        contractor_ein: "99-1234567",
        w9_on_file: true,
        first_name: "Dan",
        last_name: "Pangelinan"
      )
      create(
        :employee,
        company: rehearsal,
        test_workspace_source_employee: live_contractor,
        employment_type: "contractor",
        contractor_type: "individual",
        business_name: nil,
        contractor_ein: nil,
        w9_on_file: false,
        first_name: "Dan",
        last_name: "Pangelinan"
      )
      w9_upload_bytes = "%PDF-1.4\n%live-w9\n%%EOF\n"
      w9_key = upload_bytes!(
        StagingStoragePolicy.new_key("signed_forms/company_#{target_company.id}/w9/2026/08/#{SecureRandom.uuid}.pdf"),
        w9_upload_bytes,
        content_type: "application/pdf"
      )
      w9_upload = EmployeeSignedFormUpload.create!(
        company: target_company,
        employee: live_contractor,
        uploaded_by: actor,
        form_kind: "w9",
        received_on: Date.new(2026, 8, 1),
        legibility_confirmed_at: Time.current,
        original_filename: "w9.pdf",
        content_type: "application/pdf",
        byte_size: w9_upload_bytes.bytesize,
        sha256: Digest::SHA256.hexdigest(w9_upload_bytes),
        storage_key: w9_key,
        scan_status: "not_scanned"
      )
      w9_payload = QuickbooksHistory::CanonicalJson.normalize({ "line1_name" => "Pacific Services LLC", "tin_type" => "ein", "tin_last4" => "4567" })
      w9_submission = EmployeeW9Submission.create!(
        company: target_company,
        employee: live_contractor,
        source: "paper_upload",
        signed_form_upload: w9_upload,
        upload_form_kind: "w9",
        payload: w9_payload,
        payload_sha256: Digest::SHA256.hexdigest(JSON.generate(w9_payload)),
        received_on: Date.new(2026, 8, 1)
      )
      EmployeeW9ReviewRequest.create!(
        company: target_company,
        employee: live_contractor,
        submission: w9_submission,
        status: "applied",
        reviewed_by: reviewer,
        reviewed_at: Time.current,
        applied_at: Time.current
      )
      refresh_backup!

      expect { apply_promotion! }.to raise_error(ArgumentError, /applied Digital W-9 on the live client whose tax profile differs/)
    end

    it "refuses promotion when a mapped live contractor has an applied Digital W-9 whose legal name differs from rehearsal" do
      live_contractor = create(
        :employee,
        company: target_company,
        employment_type: "contractor",
        contractor_type: "individual",
        business_name: nil,
        contractor_ein: nil,
        ssn_encrypted: "900-41-7777",
        w9_on_file: true,
        first_name: "Daniela",
        last_name: "Pangelinan"
      )
      create(
        :employee,
        company: rehearsal,
        test_workspace_source_employee: live_contractor,
        employment_type: "contractor",
        contractor_type: "individual",
        business_name: nil,
        contractor_ein: nil,
        ssn_encrypted: "900-41-7777",
        w9_on_file: true,
        first_name: "Dan",
        last_name: "Pangelinan"
      )
      w9_upload_bytes = "%PDF-1.4\n%live-w9-name\n%%EOF\n"
      w9_key = upload_bytes!(
        StagingStoragePolicy.new_key("signed_forms/company_#{target_company.id}/w9/2026/08/#{SecureRandom.uuid}.pdf"),
        w9_upload_bytes,
        content_type: "application/pdf"
      )
      w9_upload = EmployeeSignedFormUpload.create!(
        company: target_company,
        employee: live_contractor,
        uploaded_by: actor,
        form_kind: "w9",
        received_on: Date.new(2026, 8, 1),
        legibility_confirmed_at: Time.current,
        original_filename: "w9-name.pdf",
        content_type: "application/pdf",
        byte_size: w9_upload_bytes.bytesize,
        sha256: Digest::SHA256.hexdigest(w9_upload_bytes),
        storage_key: w9_key,
        scan_status: "not_scanned"
      )
      w9_payload = QuickbooksHistory::CanonicalJson.normalize({ "line1_name" => "Daniela Pangelinan", "tin_type" => "ssn", "tin_last4" => "7777" })
      w9_submission = EmployeeW9Submission.create!(
        company: target_company,
        employee: live_contractor,
        source: "paper_upload",
        signed_form_upload: w9_upload,
        upload_form_kind: "w9",
        payload: w9_payload,
        payload_sha256: Digest::SHA256.hexdigest(JSON.generate(w9_payload)),
        received_on: Date.new(2026, 8, 1)
      )
      EmployeeW9ReviewRequest.create!(
        company: target_company,
        employee: live_contractor,
        submission: w9_submission,
        status: "applied",
        reviewed_by: reviewer,
        reviewed_at: Time.current,
        applied_at: Time.current
      )
      refresh_backup!

      expect { apply_promotion! }.to raise_error(ArgumentError, /applied Digital W-9 on the live client whose tax profile differs/)
    end

    it "cleans up an orphaned object when an SDK retry raises ObjectAlreadyExistsError after an ambiguous PUT" do
      ceremony = W4CeremonyVersion.create!(
        company: rehearsal,
        ceremony_kind: "assisted_in_person",
        version: "ambiguous-retry-412-v1",
        text: "Synthetic assisted ceremony"
      )
      _session, sig, _pdf = build_assisted_w4_bundle!(
        employee: source_employee,
        ceremony: ceremony,
        signed_on: "2026-08-25"
      )
      refresh_backup!

      attempted_keys = []
      allow(storage).to receive(:upload_immutable_private).and_wrap_original do |method, key, *args, **kwargs|
        attempted_keys << key
        method.call(key, *args, **kwargs)
        raise R2StorageService::ObjectAlreadyExistsError, "simulated 412 on SDK retry after first PUT succeeded"
      end

      expect { apply_promotion! }.to raise_error(ArgumentError, /could not be copied/)
      expect(attempted_keys.size).to eq(1)
      expect(storage.exists?(attempted_keys.first)).to be(false)
      expect(storage.exists?(sig.pdf_storage_key)).to be(true)
    end

    it "does not delete a pre-existing object when storage reports the key already exists before PUT" do
      ceremony = W4CeremonyVersion.create!(
        company: rehearsal,
        ceremony_kind: "assisted_in_person",
        version: "preexisting-key-v1",
        text: "Synthetic assisted ceremony"
      )
      _session, _sig, _pdf = build_assisted_w4_bundle!(
        employee: source_employee,
        ceremony: ceremony,
        signed_on: "2026-08-25"
      )
      refresh_backup!

      deleted_keys = []
      allow(storage).to receive(:delete).and_wrap_original do |method, key, *args, **kwargs|
        deleted_keys << key
        method.call(key, *args, **kwargs)
      end
      allow(storage).to receive(:exists?).and_return(true)
      expect(storage).not_to receive(:upload_immutable_private)

      expect { apply_promotion! }.to raise_error(ArgumentError, /could not be copied: Storage object already exists/)
      expect(deleted_keys).to be_empty
    end

    it "cleans up an orphaned object when R2 writes bytes and then raises UploadError" do
      ceremony = W4CeremonyVersion.create!(
        company: rehearsal,
        ceremony_kind: "assisted_in_person",
        version: "ambiguous-put-v1",
        text: "Synthetic assisted ceremony"
      )
      _session, sig, _pdf = build_assisted_w4_bundle!(
        employee: source_employee,
        ceremony: ceremony,
        signed_on: "2026-08-25"
      )
      refresh_backup!

      attempted_keys = []
      allow(storage).to receive(:upload_immutable_private).and_wrap_original do |method, key, *args, **kwargs|
        attempted_keys << key
        method.call(key, *args, **kwargs)
        raise R2StorageService::UploadError, "simulated network timeout after R2 accepted PUT"
      end

      expect { apply_promotion! }.to raise_error(ArgumentError, /could not be copied/)
      expect(attempted_keys.size).to eq(1)
      expect(storage.exists?(attempted_keys.first)).to be(false)
      expect(storage.exists?(sig.pdf_storage_key)).to be(true)
    end

    it "does not instantiate R2StorageService for Preview or Apply when there is no W-4 file evidence" do
      allow(R2StorageService).to receive(:new).and_raise(R2StorageService::ConfigurationError, "R2 not configured")

      preview = MigrationPromotion::Preview.new(rehearsal: rehearsal).call
      expect(preview[:ready_to_apply]).to be(true)

      expect {
        MigrationPromotion::Apply.new(
          rehearsal: rehearsal,
          actor: actor,
          acknowledgement: MigrationPromotion::Apply::ACKNOWLEDGEMENT,
          payment_dispositions: {
            first_source_period.id => "record_only",
            second_source_period.id => "process_in_cornerstone"
          }
        ).call
      }.not_to raise_error
    end

    it "refuses promotion when stored W-4 PDF evidence is missing or fails SHA-256 verification" do
      ceremony = W4CeremonyVersion.create!(
        company: rehearsal,
        ceremony_kind: "assisted_in_person",
        version: "missing-pdf-v1",
        text: "Synthetic assisted ceremony"
      )
      _session, sig, _pdf = build_assisted_w4_bundle!(
        employee: source_employee,
        ceremony: ceremony,
        signed_on: "2026-08-25"
      )
      storage.delete(sig.pdf_storage_key)
      refresh_backup!

      expect { apply_promotion! }.to raise_error(ArgumentError, /Signed W-4 PDF evidence could not be verified/)
      expect(EmployeeW4Signature.where(company_id: target_company.id)).to be_empty
    end

    it "cleans up newly uploaded storage objects when promotion rolls back after W-4 evidence copy" do
      ceremony = W4CeremonyVersion.create!(
        company: rehearsal,
        ceremony_kind: "assisted_in_person",
        version: "rollback-v1",
        text: "Synthetic assisted ceremony"
      )
      _session, sig, _pdf = build_assisted_w4_bundle!(
        employee: source_employee,
        ceremony: ceremony,
        signed_on: "2026-08-25"
      )
      refresh_backup!

      uploaded_during_run = []
      allow(storage).to receive(:upload_immutable_private).and_wrap_original do |method, key, *args, **kwargs|
        uploaded_during_run << key
        method.call(key, *args, **kwargs)
      end
      allow_any_instance_of(MigrationPromotion::Apply).to receive(:verify!).and_raise(RuntimeError, "simulated failure")

      expect { apply_promotion! }.to raise_error(RuntimeError, "simulated failure")

      expect(uploaded_during_run.size).to eq(1)
      expect(storage.exists?(uploaded_during_run.first)).to be(false)
      expect(storage.exists?(sig.pdf_storage_key)).to be(true)
      expect(EmployeeW4Signature.where(company_id: target_company.id)).to be_empty
    end
  end

  describe "practice copies keep stripping links" do
    it "still strips W-4 evidence links and maps employee_esigned to staff in TestWorkspace::SetupCloner" do
      ceremony = W4CeremonyVersion.create!(
        company: rehearsal,
        ceremony_kind: "assisted_in_person",
        version: "practice-v1",
        text: "Synthetic ceremony"
      )
      _session, sig, _pdf = build_assisted_w4_bundle!(employee: source_employee, ceremony: ceremony, signed_on: "2026-08-25")
      req = EmployeeChangeRequest.create!(
        company: rehearsal,
        employee: source_employee,
        requested_by: actor,
        request_kind: "w4",
        status: :approved,
        reviewed_by: reviewer,
        reviewed_at: Time.current,
        employee_w4_signature: sig,
        proposed_changes: sig.election_attributes,
        original_values: {}
      )
      election = source_employee.employee_w4_elections.create!(
        company: rehearsal,
        created_by: reviewer,
        effective_on: Date.new(2026, 9, 1),
        filing_status: "married",
        additional_withholding: 25,
        w4_form_version: 2026,
        w4_signed_on: Date.new(2026, 8, 25),
        received_on: Date.new(2026, 8, 25),
        receipt_method: "assisted_esign",
        source: "employee_esigned",
        employee_w4_signature: sig,
        employee_change_request: req,
        reason: "Applied assisted W-4"
      )

      copy_attrs = election.setup_copy_attributes
      expect(copy_attrs["source"]).to eq("staff")
      expect(copy_attrs).not_to have_key("employee_w4_signature_id")
      expect(copy_attrs).not_to have_key("employee_change_request_id")
      expect(copy_attrs).not_to have_key("employee_withholding_letter_id")
      expect(copy_attrs).not_to have_key("corrects_election_id")
    end
  end

  describe "assisted session digest uniqueness constraints" do
    it "keeps open launch grants globally unique while allowing promoted terminal sessions across companies" do
      now = Time.current
      shared_grant = Digest::SHA256.hexdigest("global-open-grant-#{SecureRandom.hex(8)}")
      EmployeeW4AssistedSession.create!(
        company: rehearsal,
        employee: source_employee,
        form_kind: "w4",
        form_year: 2026,
        assisted_by_user: actor,
        assisted_by_role: "cornerstone_staff",
        launch_grant_digest: shared_grant,
        launch_grant_expires_at: now + 2.minutes,
        assisted_id_type: "guam_driver_license",
        assisted_id_attested_at: now,
        manager_step_up_at: now,
        manager_auth_level: "second_factor",
        manager_session_ref_sha256: Digest::SHA256.hexdigest("mgr-open-1"),
        device_ip_address: "192.0.2.60",
        device_user_agent: "Synthetic Browser",
        status: "pending_handoff",
        started_at: now,
        expires_at: now + 30.minutes,
        visited_steps: {}
      )

      expect {
        EmployeeW4AssistedSession.create!(
          company: target_company,
          employee: target_employee,
          form_kind: "w4",
          form_year: 2026,
          assisted_by_user: actor,
          assisted_by_role: "cornerstone_staff",
          launch_grant_digest: shared_grant,
          launch_grant_expires_at: now + 2.minutes,
          assisted_id_type: "guam_driver_license",
          assisted_id_attested_at: now,
          manager_step_up_at: now,
          manager_auth_level: "second_factor",
          manager_session_ref_sha256: Digest::SHA256.hexdigest("mgr-open-2"),
          device_ip_address: "192.0.2.61",
          device_user_agent: "Synthetic Browser",
          status: "pending_handoff",
          started_at: now,
          expires_at: now + 30.minutes,
          visited_steps: {}
        )
      }.to raise_error(ActiveRecord::RecordNotUnique)
    end
  end

  describe "enforced RLS isolation" do
    let(:connection) { ApplicationRecord.connection }

    it "promotes W-4 evidence including employee_tax_id_history under enforced RLS and isolates tenants" do
      unrelated_company = create(:company, organization: organization, name: "Synthetic Unrelated Client")
      ceremony = W4CeremonyVersion.create!(
        company: rehearsal,
        ceremony_kind: "assisted_in_person",
        version: "rls-assisted-v1",
        text: "Synthetic RLS assisted ceremony"
      )
      _session, sig, _pdf = build_assisted_w4_bundle!(
        employee: source_employee,
        ceremony: ceremony,
        signed_on: "2026-08-20"
      )
      req = EmployeeChangeRequest.create!(
        company: rehearsal,
        employee: source_employee,
        requested_by: actor,
        request_kind: "w4",
        status: :approved,
        reviewed_by: reviewer,
        reviewed_at: Time.current,
        employee_w4_signature: sig,
        proposed_changes: sig.election_attributes,
        original_values: {}
      )
      source_employee.employee_w4_elections.create!(
        company: rehearsal,
        created_by: reviewer,
        effective_on: Date.new(2026, 9, 1),
        filing_status: "married",
        additional_withholding: 25,
        w4_form_version: 2026,
        w4_signed_on: Date.new(2026, 8, 20),
        received_on: Date.new(2026, 8, 20),
        receipt_method: "assisted_esign",
        source: "employee_esigned",
        employee_w4_signature: sig,
        employee_change_request: req,
        reason: "RLS assisted W-4"
      )
      source_employee.update!(ssn_encrypted: "900-41-8888")
      refresh_backup!

      RlsSpecContext.strict do
        enforce_as_runtime_role!

        TenantScope.as_system(reason: "Promote rehearsal under enforced RLS") do
          apply_promotion!
          EmployeeW4Signature.where(company_id: target_company.id).pluck(:pdf_storage_key).each { |k| created_storage_keys << k }
        end

        TenantScope.with_company(target_company.id) do
          expect(W4CeremonyVersion.pluck(:company_id)).to eq([ target_company.id ])
          expect(EmployeeW4AssistedSession.pluck(:company_id)).to eq([ target_company.id ])
          expect(EmployeeW4Signature.pluck(:company_id)).to eq([ target_company.id ])
          expect(EmployeeChangeRequest.w4.pluck(:company_id)).to eq([ target_company.id ])
          expect(EmployeeW4Election.pluck(:company_id)).to eq([ target_company.id ])
          # Without app.tax_id_history_access, employee_tax_id_history stays hidden even inside target_company!
          expect(EmployeeTaxIdHistory.count).to eq(0)
          expect(
            EmployeeTaxIdHistory.w4_ssn_matches_history?(
              employee: target_employee,
              ssn_last4: "1111",
              fingerprint: W4SsnFingerprint.compute("900-41-1111"),
              version: 1
            )
          ).to be(true)
        end

        TenantScope.with_company(rehearsal.id) do
          expect(EmployeeW4Signature.pluck(:company_id)).to eq([ rehearsal.id ])
          expect(EmployeeW4AssistedSession.pluck(:company_id)).to eq([ rehearsal.id ])
        end

        TenantScope.with_company(unrelated_company.id) do
          expect(W4CeremonyVersion.count).to eq(0)
          expect(EmployeeW4AssistedSession.count).to eq(0)
          expect(EmployeeW4Signature.count).to eq(0)
          expect(EmployeeChangeRequest.w4.count).to eq(0)
          expect(EmployeeW4Election.count).to eq(0)
          expect(EmployeeTaxIdHistory.count).to eq(0)
        end
      end
    end
  end
end
