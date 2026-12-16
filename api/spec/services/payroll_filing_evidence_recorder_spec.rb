# frozen_string_literal: true

require "rails_helper"

RSpec.describe PayrollFilingEvidenceRecorder do
  let(:company) { create(:company) }
  let(:department) { create(:department, company: company) }
  let(:actor) { create(:user, company: company, organization: company.organization, role: "accountant") }
  let(:document) { create(:client_document, company: company, uploaded_by: actor, category: "filing_evidence", visible_to_client: false) }
  let(:source) do
    PayrollFilingSourceSnapshot::Result.new(
      snapshot: { schema_version: "v1", company_id: company.id },
      fingerprint: "a" * 64
    )
  end

  before do
    allow(PayrollFilingSourceSnapshot).to receive(:new).and_return(instance_double(PayrollFilingSourceSnapshot, call: source))
  end

  def ready_quarterly_workflow
    packet = QuarterlyCompliancePacket.find_or_create_for!(company: company, year: 2026, quarter: 2, user: actor)
    packet.quarterly_compliance_tasks.update_all(status: "ready_to_file")
    packet
  end

  def record_event(event_type:, filing_type: "w1", evidence: document, **overrides)
    described_class.new(
      company: company,
      actor: actor,
      evidence_document: evidence,
      attributes: {
        filing_type: filing_type,
        tax_year: 2026,
        quarter: filing_type.in?(PayrollFilingRecord::ANNUAL_TYPES) ? nil : 2,
        event_type: event_type,
        occurred_at: Time.current.iso8601,
        reference_number: "REF-#{SecureRandom.hex(3)}",
        preparer_name: "Dana Accountant",
        signer_name: filing_type == "form_500_payment" ? nil : "Authorized Owner",
        idempotency_key: SecureRandom.uuid,
        **overrides
      }
    ).call
  end

  def ready_w2_workflow
    company.update!(ein: "12-3456789")
    period = create(:pay_period, :committed, company: company, start_date: Date.new(2026, 1, 1), end_date: Date.new(2026, 1, 14), pay_date: Date.new(2026, 1, 18))
    employee = create(:employee, company: company, department: department)
    create(:payroll_item, company: company, employee: employee, pay_period: period, gross_pay: 100, reported_tips: 0)
    fingerprint = W2FilingInputsFingerprint.new(company: company, year: 2026).call
    readiness = W2FilingReadiness.create!(company: company, year: 2026, status: "filing_ready",
      preflight_fingerprint: fingerprint, ready_fingerprint: fingerprint, marked_ready_at: Time.current, marked_ready_by: actor)
    [ readiness, employee ]
  end

  it "rejects stale W-2 submission evidence without creating an agency record or event" do
    readiness, employee = ready_w2_workflow
    employee.update!(address_line1: "Changed after filing review")
    expect { record_event(event_type: "submitted", filing_type: "w2_gu_w3_ss") }
      .to raise_error(described_class::Error, /readiness is stale/)
    expect(PayrollFilingRecord.where(company: company)).to be_empty
    expect(PayrollFilingEvent.where(company: company)).to be_empty
    expect(readiness.reload.status).to eq("filing_ready")
  end

  describe "2026 1099-NEC submissions" do
    let!(:contractor) do
      create(:employee, :contractor, company: company, department: department, ssn_encrypted: "345-67-7890",
        address_line1: "7 Route 8", city: "Maite", state: "GU", zip: "96910")
    end

    before do
      create(:information_return_threshold, tax_year: 2026, threshold_amount: 2_000)
      period = create(:pay_period, :committed, company: company, start_date: Date.new(2026, 5, 1), end_date: Date.new(2026, 5, 14), pay_date: Date.new(2026, 5, 18))
      create(:payroll_item, company: company, employee: contractor, pay_period: period, employment_type: "contractor", gross_pay: 2_500, withholding_tax: 0)
      create(:payroll_filing_responsibility, :annual, company: company, filing_type: "form_1099", responsible_party: "cornerstone", source_cutoff_date: nil)
    end

    def mark_ready
      fingerprint = Form1099InputsFingerprint.new(company: company.reload, year: 2026).call
      Form1099FilingReadiness.find_or_initialize_by(company: company, tax_year: 2026)
        .update!(ready_fingerprint: fingerprint, marked_ready_at: Time.current, marked_ready_by: actor, marked_ready_by_name: actor.name)
    end

    it "needs the 1099s marked ready on the current inputs" do
      expect { record_event(event_type: "submitted", filing_type: "form_1099_nec") }.to raise_error(described_class::Error, /Mark the 2026 1099s ready/)

      mark_ready
      contractor.update_columns(zip: "96911")
      expect { record_event(event_type: "submitted", filing_type: "form_1099_nec") }.to raise_error(described_class::Error, /changed after they were marked ready/)
      expect(PayrollFilingRecord.where(company: company)).to be_empty

      mark_ready
      download = AuditLog.record!(user: actor, company_id: company.id, action: "pub1220#download", record_type: "Company",
        metadata: { year: 2026, mode: "final", readiness_fingerprint: Form1099InputsFingerprint.new(company: company.reload, year: 2026).call }.merge(FilingFileDigest.audit_metadata("final 1099 bytes")))
      expect(record_event(event_type: "submitted", filing_type: "form_1099_nec", download_audit_id: download.id).payroll_filing_record.filing_type).to eq("form_1099_nec")
    end

    it "refuses evidence in a year with no 1099s, with the checklist's message" do
      contractor.payroll_items.sole.update_columns(gross_pay: 1_500)

      expect { record_event(event_type: "submitted", filing_type: "form_1099_nec") }.to raise_error(described_class::Error, "No 1099s to file for 2026")
      expect(PayrollFilingRecord.where(company: company)).to be_empty
    end
  end

  it "accepts evidence for current revalidated W-2 inputs" do
    ready_w2_workflow
    download = AuditLog.record!(user: actor, company_id: company.id, action: "efw2#download", record_type: "Company",
      metadata: { year: 2026, mode: "final", file_digest: FilingFileDigest.call("final filing bytes"), digest_alg: FilingFileDigest::ALGORITHM, readiness_fingerprint: W2FilingInputsFingerprint.new(company: company, year: 2026).call })
    event = record_event(event_type: "submitted", filing_type: "w2_gu_w3_ss", agency: "ssa", download_audit_id: download.id)
    expect(event.event_type).to eq("submitted")
    expect(event.payroll_filing_record.filing_type).to eq("w2_gu_w3_ss")
  end

  it "records submission and later acceptance as an append-only evidence timeline" do
    ready_quarterly_workflow

    submitted = record_event(event_type: "submitted")
    accepted = record_event(event_type: "accepted")

    filing = submitted.payroll_filing_record.reload
    expect(filing).to have_attributes(status: "accepted", confirmation_number: accepted.reference_number)
    expect(filing.events.pluck(:event_type)).to eq(%w[submitted accepted])
    expect(filing.events.pluck(:evidence_document_id)).to all(eq(document.id))
    expect(filing.source_fingerprint).to eq("a" * 64)
  end

  it "normalizes optional signer fields before retaining evidence" do
    ready_quarterly_workflow

    event = record_event(
      event_type: "submitted",
      signer_name: "  Authorized Owner  ",
      signer_title: "  President  "
    )

    expect(event).to have_attributes(signer_name: "Authorized Owner", signer_title: "President")
  end

  it "does not let an outcome create a filing that was never submitted" do
    expect { record_event(event_type: "accepted") }
      .to raise_error(described_class::Error, "The first event must record the submission")
  end

  [ [ 0, 1 ], [ 3000, 2 ] ].each do |amount, box|
    it "records filing evidence for box #{box} without Schedule B" do
      determination = create(:federal_deposit_schedule_determination, :reviewed, company: company)
      editor = create(:user, company: company)
      determination.update!(last_edited_by: editor, reviewed_at: nil, reviewed_by: nil)
      determination.confirm!(reviewer: actor, version: determination.lock_version)
      packet = ready_quarterly_workflow
      if amount.positive?
        employee = create(:employee, company: company, department: department)
        period = create(:pay_period, :committed, company: company, pay_date: Date.new(2026, 4, 15),
          start_date: Date.new(2026, 4, 1), end_date: Date.new(2026, 4, 14))
        create(:payroll_item, company: company, employee: employee, pay_period: period, gross_pay: 20_000,
          social_security_tax: 1240, employer_social_security_tax: 1240, medicare_tax: 290, employer_medicare_tax: 290)
      end
      task = packet.quarterly_compliance_tasks.find_by!(task_type: "federal_941")
      preparation = QuarterlyCompliancePacketBuilder.new(company, 2026, 2).federal_filing_preparation
      task.update!(data: { "reviewed_preparation" => task.federal_review_snapshot(preparation) })
      packet.quarterly_compliance_tasks.find_by!(task_type: "schedule_b").update!(status: "not_required")
      event = record_event(event_type: "submitted", filing_type: "federal_941")
      expect(event.source_snapshot.dig("federal_941", "preparation", "line16_box")).to eq(box)
      expect(event.source_snapshot.dig("federal_941", "determination", "prior_year_no_trigger")).to be(true)
    end
  end

  it "retains the prepared Form 941 and its evidence after a second look" do
    confirmer = create(:user, company: company, role: "super_admin")
    reviewer = create(:user, company: company, role: "manager")
    determination = create(:federal_deposit_schedule_determination, company: company, last_edited_by: confirmer)
    determination.confirm!(reviewer: confirmer, version: determination.lock_version, override_reason: "Checked the synthetic filing evidence")
    snapshot = determination.confirmation_snapshot
    packet = ready_quarterly_workflow
    task = packet.quarterly_compliance_tasks.find_by!(task_type: "federal_941")
    builder = QuarterlyCompliancePacketBuilder.new(company, 2026, 2)
    preparation = builder.federal_filing_preparation
    expect(preparation).to include(needs_second_review: true)
    task.update!(data: { "reviewed_preparation" => task.federal_review_snapshot(preparation) })
    packet.quarterly_compliance_tasks.find_by!(task_type: "schedule_b").update!(status: "not_required")

    determination.second_review!(reviewer: reviewer, version: determination.lock_version)

    after_review = QuarterlyCompliancePacketBuilder.new(company, 2026, 2).federal_filing_preparation
    expect(after_review).to include(needs_second_review: false, determination_version: preparation.fetch(:determination_version))
    event = record_event(event_type: "submitted", filing_type: "federal_941")
    expect(event.source_snapshot.dig("federal_941", "determination")).to eq(snapshot)
  end

  it "requires the Form 941 task and Schedule B attachment to be ready together" do
    create(:federal_deposit_schedule_determination, :reviewed, company: company,
      next_day_trigger_on: Date.new(2026, 4, 16), next_day_trigger_source: "Synthetic reviewed trigger")
    packet = ready_quarterly_workflow
    task = packet.quarterly_compliance_tasks.find_by!(task_type: "federal_941")
    preparation = QuarterlyCompliancePacketBuilder.new(company, 2026, 2).federal_filing_preparation
    task.update!(data: { "reviewed_preparation" => task.federal_review_snapshot(preparation) })
    packet.quarterly_compliance_tasks.find_by!(task_type: "schedule_b").update_column(:status, "needs_review")

    expect { record_event(event_type: "submitted", filing_type: "federal_941") }
      .to raise_error(described_class::Error, /Mark Schedule B ready/)
  end

  it "requires retained internal evidence from the same company" do
    ready_quarterly_workflow
    public_document = create(:client_document, company: company, uploaded_by: actor, category: "filing_evidence", visible_to_client: true)

    expect { record_event(event_type: "submitted", evidence: public_document) }
      .to raise_error(described_class::Error, /retained as an internal document/)
  end

  it "does not accept an unrelated internal document as filing evidence" do
    ready_quarterly_workflow
    unrelated_document = create(:client_document, company: company, uploaded_by: actor, category: "misc", visible_to_client: false)

    expect { record_event(event_type: "submitted", evidence: unrelated_document) }
      .to raise_error(described_class::Error, "Choose a filing-evidence document")
  end

  it "stamps evidence_retained on attached documents and refuses already-archived documents" do
    ready_quarterly_workflow

    archived_doc = create(:client_document, company: company, uploaded_by: actor, category: "filing_evidence", visible_to_client: false, archived_at: 1.minute.ago, archived_by: actor)
    expect { record_event(event_type: "submitted", evidence: archived_doc) }
      .to raise_error(described_class::Error, /archived/)
    expect(PayrollFilingEvent.where(company: company)).to be_empty
    expect(archived_doc.reload.evidence_retained?).to be(false)

    event = record_event(event_type: "submitted", evidence: document)
    expect(event.evidence_document_id).to eq(document.id)
    expect(document.reload).to have_attributes(evidence_retained: true, archived_at: nil)
  end

  it "requires the primary quarterly task to be ready rather than not required" do
    packet = ready_quarterly_workflow
    packet.quarterly_compliance_tasks.find_by!(task_type: "w1").update_column(:status, "not_required")

    expect { record_event(event_type: "submitted") }
      .to raise_error(described_class::Error, "Mark W1 ready before recording the submission")
  end

  it "requires a stable idempotency key" do
    ready_quarterly_workflow

    expect { record_event(event_type: "submitted", idempotency_key: nil) }
      .to raise_error(described_class::Error, "Idempotency key is required")
  end

  it "preserves a rejection and permits a corrected resubmission with a fresh source fingerprint" do
    ready_quarterly_workflow
    record_event(event_type: "submitted")
    record_event(event_type: "rejected", notes: "Agency rejected the account identifier")
    replacement_source = PayrollFilingSourceSnapshot::Result.new(snapshot: { schema_version: "v1", revision: 2 }, fingerprint: "b" * 64)
    allow(PayrollFilingSourceSnapshot).to receive(:new).and_return(instance_double(PayrollFilingSourceSnapshot, call: replacement_source))

    record_event(event_type: "resubmitted")

    filing = PayrollFilingRecord.last
    expect(filing.status).to eq("submitted")
    expect(filing.source_fingerprint).to eq("b" * 64)
    expect(filing.events.pluck(:event_type)).to eq(%w[submitted rejected resubmitted])
  end

  it "preserves a correction trail when a previously accepted filing must be amended" do
    ready_quarterly_workflow
    record_event(event_type: "submitted")
    record_event(event_type: "accepted")
    record_event(event_type: "correction_needed", notes: "A later payroll correction changed taxable wages")
    record_event(event_type: "resubmitted")

    filing = PayrollFilingRecord.last
    expect(filing.status).to eq("submitted")
    expect(filing.events.pluck(:event_type)).to eq(%w[submitted accepted correction_needed resubmitted])
  end

  it "rejects an event timestamp earlier than the retained filing history" do
    ready_quarterly_workflow
    original_time = 2.hours.ago.change(usec: 0)
    record_event(event_type: "submitted", occurred_at: original_time.iso8601)

    expect { record_event(event_type: "accepted", occurred_at: (original_time - 1.minute).iso8601) }
      .to raise_error(described_class::Error, "Event date and time cannot be before the previous filing event")
  end

  it "prevents filing evidence from being edited or deleted" do
    ready_quarterly_workflow
    event = record_event(event_type: "submitted")

    expect(event.update(notes: "changed")).to be(false)
    expect(event.errors.full_messages).to include("Filing evidence history is append-only")
    expect(event.destroy).to be(false)
  end

  it "rejects direct SQL updates at the database boundary" do
    ready_quarterly_workflow
    event = record_event(event_type: "submitted")

    expect do
      PayrollFilingEvent.connection.execute(
        "UPDATE payroll_filing_events SET notes = 'rewritten' WHERE id = #{Integer(event.id)}"
      )
    end.to raise_error(ActiveRecord::StatementInvalid, /append-only/)
  end

  it "rejects direct SQL deletes at the database boundary" do
    ready_quarterly_workflow
    event = record_event(event_type: "submitted")

    expect do
      PayrollFilingEvent.connection.execute(
        "DELETE FROM payroll_filing_events WHERE id = #{Integer(event.id)}"
      )
    end.to raise_error(ActiveRecord::StatementInvalid, /append-only/)
  end

  describe "preserved-lineage and OFF-safe replacement originals (p1.02)" do
    let(:org_admin) { create(:user, company: company, organization: company.organization, role: "org_admin") }

    def enable_filing_corrections_switch!
      ModuleSwitch.turn_on!(
        company,
        ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY,
        actor: org_admin,
        expected_id: nil
      )
    end

    def disable_filing_corrections_switch!(activation)
      ModuleSwitch.turn_off!(
        company,
        ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY,
        actor: org_admin,
        expected_id: activation.id,
        reason: "Testing OFF-safe lineage behavior"
      )
    end

    def ready_q3_w1_workflow
      packet = QuarterlyCompliancePacket.find_or_create_for!(company: company, year: 2026, quarter: 3, user: actor)
      packet.quarterly_compliance_tasks.update_all(status: "ready_to_file")
      packet
    end

    it "preserves original submission confirmation, timestamp, and snapshot on outcomes and creates numbered replacement originals across switch OFF" do
      ready_q3_w1_workflow
      activation = enable_filing_corrections_switch!

      t1 = Time.zone.parse("2026-10-15T09:00:00+10:00")
      t2 = Time.zone.parse("2026-10-16T11:30:00+10:00")
      t3 = Time.zone.parse("2026-10-17T14:00:00+10:00")
      t4 = Time.zone.parse("2026-10-18T16:15:00+10:00")

      submit1 = record_event(event_type: "submitted", quarter: 3, occurred_at: t1.iso8601, reference_number: "W1-Q3-ORIG-1")
      expect(submit1).to have_attributes(request_target_record_id: nil, request_target_omitted: true)
      attempt1 = submit1.payroll_filing_record.reload
      expect(attempt1).to have_attributes(
        filing_kind: "original",
        sequence_number: 1,
        lineage_preserved: true,
        status: "submitted",
        confirmation_number: "W1-Q3-ORIG-1",
        submitted_at: t1,
        source_fingerprint: "a" * 64
      )

      # Turn the switch OFF before outcome & replacement original to prove OFF-safe behavior
      disable_filing_corrections_switch!(activation)

      # Omitting filing_record_id on a preserved chain raises Conflict
      expect do
        record_event(
          event_type: "rejected",
          quarter: 3,
          occurred_at: t2.iso8601,
          reference_number: "DRT-REJ-OMITTED",
          notes: "Omitted ID must conflict"
        )
      end.to raise_error(described_class::Conflict, /Specify filing_record_id/)

      reject1 = record_event(
        event_type: "rejected",
        quarter: 3,
        filing_record_id: attempt1.id,
        occurred_at: t2.iso8601,
        reference_number: "DRT-REJ-1",
        notes: "Incorrect EIN formatting on Guam W-1"
      )
      expect(reject1).to have_attributes(
        payroll_filing_record_id: attempt1.id,
        request_target_record_id: attempt1.id,
        request_target_omitted: false
      )
      expect(attempt1.reload).to have_attributes(
        status: "rejected",
        confirmation_number: "W1-Q3-ORIG-1",
        submitted_at: t1,
        resolved_at: t2,
        source_fingerprint: "a" * 64,
        superseded_at: nil
      )

      replacement_source = PayrollFilingSourceSnapshot::Result.new(
        snapshot: { schema_version: "v1", company_id: company.id, revision: 2 },
        fingerprint: "b" * 64
      )
      allow(PayrollFilingSourceSnapshot).to receive(:new).and_return(instance_double(PayrollFilingSourceSnapshot, call: replacement_source))

      resubmit2 = record_event(
        event_type: "resubmitted",
        quarter: 3,
        filing_record_id: attempt1.id,
        occurred_at: t3.iso8601,
        reference_number: "W1-Q3-ORIG-2"
      )
      expect(resubmit2).to have_attributes(
        request_target_record_id: attempt1.id,
        request_target_omitted: false
      )
      attempt2 = resubmit2.payroll_filing_record.reload

      # Attempt #1 is preserved immutably with its exact rejected status & evidence
      expect(attempt1.reload).to have_attributes(
        status: "rejected",
        confirmation_number: "W1-Q3-ORIG-1",
        submitted_at: t1,
        resolved_at: t2,
        superseded_at: t3,
        source_fingerprint: "a" * 64,
        lineage_preserved: true
      )
      expect(attempt1.events.pluck(:event_type)).to eq(%w[submitted rejected])

      # Attempt #2 is the new numbered replacement original
      expect(attempt2).to have_attributes(
        filing_kind: "original",
        sequence_number: 2,
        supersedes_filing_record_id: attempt1.id,
        lineage_preserved: true,
        status: "submitted",
        confirmation_number: "W1-Q3-ORIG-2",
        submitted_at: t3,
        superseded_at: nil,
        source_fingerprint: "b" * 64
      )
      expect(attempt2.events.pluck(:event_type)).to eq(%w[resubmitted])

      # Targeting superseded Attempt #1 or omitting filing_record_id both raise Conflict
      expect do
        record_event(
          event_type: "accepted",
          quarter: 3,
          filing_record_id: attempt1.id,
          occurred_at: t4.iso8601,
          reference_number: "DRT-STALE-1"
        )
      end.to raise_error(described_class::Conflict, /Superseded filing records cannot be updated/)

      expect do
        record_event(
          event_type: "accepted",
          quarter: 3,
          occurred_at: t4.iso8601,
          reference_number: "DRT-OMIT-2"
        )
      end.to raise_error(described_class::Conflict, /Specify filing_record_id/)

      accept2 = record_event(
        event_type: "accepted",
        quarter: 3,
        filing_record_id: attempt2.id,
        occurred_at: t4.iso8601,
        reference_number: "DRT-ACC-2"
      )
      expect(accept2).to have_attributes(
        payroll_filing_record_id: attempt2.id,
        request_target_record_id: attempt2.id,
        request_target_omitted: false
      )
      expect(attempt2.reload).to have_attributes(
        status: "accepted",
        confirmation_number: "W1-Q3-ORIG-2",
        submitted_at: t3,
        resolved_at: t4,
        source_fingerprint: "b" * 64
      )
      expect(attempt2.events.pluck(:event_type)).to eq(%w[resubmitted accepted])
    end

    it "stamps lineage_preserved on an existing legacy row when transitioned while switch is ON and supports replacement after accepted_with_errors and needs_correction" do
      ready_q3_w1_workflow
      t1 = Time.zone.parse("2026-10-15T09:00:00+10:00")
      t2 = Time.zone.parse("2026-10-16T09:00:00+10:00")
      t3 = Time.zone.parse("2026-10-17T09:00:00+10:00")
      t4 = Time.zone.parse("2026-10-18T09:00:00+10:00")

      # Submit while switch is OFF (legacy row)
      submit1 = record_event(event_type: "submitted", quarter: 3, occurred_at: t1.iso8601, reference_number: "W1-LEGACY-1")
      attempt1 = submit1.payroll_filing_record.reload
      expect(attempt1.lineage_preserved?).to be(false)

      # Turn switch ON before recording outcome
      enable_filing_corrections_switch!

      record_event(event_type: "accepted_with_errors", quarter: 3, filing_record_id: attempt1.id, occurred_at: t2.iso8601, reference_number: "DRT-ERR-1", notes: "Minor wage discrepancy")
      expect(attempt1.reload).to have_attributes(
        lineage_preserved: true,
        status: "accepted_with_errors",
        confirmation_number: "W1-LEGACY-1",
        resolved_at: t2
      )

      record_event(event_type: "correction_needed", quarter: 3, filing_record_id: attempt1.id, occurred_at: t3.iso8601, reference_number: "CORR-REQ-1", notes: "Agency requested replacement original")
      expect(attempt1.reload).to have_attributes(
        status: "needs_correction",
        resolved_at: t2,
        confirmation_number: "W1-LEGACY-1"
      )

      resubmit = record_event(event_type: "resubmitted", quarter: 3, filing_record_id: attempt1.id, occurred_at: t4.iso8601, reference_number: "W1-REPLACE-2")
      expect(attempt1.reload).to have_attributes(status: "needs_correction", superseded_at: t4)
      expect(resubmit.payroll_filing_record).to have_attributes(
        sequence_number: 2,
        supersedes_filing_record_id: attempt1.id,
        lineage_preserved: true,
        status: "submitted",
        confirmation_number: "W1-REPLACE-2"
      )
    end

    it "refuses correction_needed and replacement original with a clear amendment message across accepted and accepted_with_errors when an amendment child exists" do
      ready_q3_w1_workflow
      enable_filing_corrections_switch!

      t1 = Time.zone.parse("2026-10-15T09:00:00+10:00")
      t2 = Time.zone.parse("2026-10-16T09:00:00+10:00")
      t3 = Time.zone.parse("2026-10-17T09:00:00+10:00")

      submit1 = record_event(event_type: "submitted", quarter: 3, occurred_at: t1.iso8601, reference_number: "W1-ORIG-AMEND")
      original = submit1.payroll_filing_record.reload
      record_event(event_type: "accepted_with_errors", quarter: 3, filing_record_id: original.id, occurred_at: t2.iso8601, reference_number: "DRT-AWE-1", notes: "Accepted with wage notice")
      original.reload

      PayrollFilingRecord.create!(
        company: company,
        filing_type: "w1",
        tax_year: 2026,
        quarter: 3,
        filing_kind: "amendment",
        sequence_number: 1,
        lineage_preserved: true,
        supersedes_filing_record: original,
        effective_baseline_filing_record: original,
        status: "submitted",
        submitted_at: t3,
        confirmation_number: "W1-AMEND-1",
        source_fingerprint: "c" * 64
      )

      expect do
        record_event(event_type: "correction_needed", quarter: 3, filing_record_id: original.id, occurred_at: (t3 + 1.hour).iso8601, reference_number: "CORR-BLOCK", notes: "Should fail")
      end.to raise_error(described_class::Error, /already has an amendment filed against it\. Further corrections must proceed as a new amendment/)

      expect do
        record_event(event_type: "resubmitted", quarter: 3, filing_record_id: original.id, occurred_at: (t3 + 1.hour).iso8601, reference_number: "RESUB-BLOCK")
      end.to raise_error(described_class::Error, /already has an amendment filed against it\. Further corrections must proceed as a new amendment/)
    end
  end

  describe "transactional Form 941-X filing-evidence binding" do
    include ActiveSupport::Testing::TimeHelpers

    let(:org_admin) { create(:user, company: company, organization: company.organization, role: :org_admin) }
    let(:f941x_service) { Form941x::CorrectionService.new(actor: org_admin) }

    around { |example| travel_to(Time.utc(2026, 12, 10, 2, 0, 0)) { example.run } }

    before do
      ModuleSwitch.turn_on!(company, Form941xCorrection::SWITCH_KEY, actor: org_admin, expected_id: nil)
    end

    def ready_form_941x(original: nil, process_type: "underreported", quarter: 3, tax_year: 2026, lines: nil, **attrs)
      default_lines = if process_type == "underreported"
        { "line_8_ss_wages" => { "corrected" => "11000.00", "previously_reported" => "10000.00" } }
      else
        { "line_8_ss_wages" => { "corrected" => "9000.00", "previously_reported" => "10000.00" } }
      end
      part2 = case process_type
      when "overreported_adjustment" then { "line_4a_repaid_or_reimbursed" => true }
      when "overreported_claim" then { "line_5a_repaid_or_reimbursed" => true }
      else {}
      end
      correction = f941x_service.create!(company: company, attributes: {
        tax_year: tax_year,
        quarter: quarter,
        process_type: process_type,
        original_filing_record_id: original&.id,
        overreporting_recovery_kind: process_type == "underreported" ? nil : "paid_refund_or_credit",
        overpayment_paid_on: process_type == "underreported" ? nil : "2026-10-15",
        lookback_eligible_payment_total: process_type == "underreported" ? nil : "200.00",
        discovery_date: "2026-11-20",
        amended_schedule_b: { "depositor_schedule" => "monthly" },
        part2_certifications: part2,
        cawr_w2_certification: {
          "line_3_certified" => true,
          "w2_status" => "w2_not_yet_filed",
          "w2c_required" => false,
          "explanation" => "Current-year W-2s not yet filed."
        },
        part4_explanation: "Omitted bonus wages corrected.",
        line_values: lines || default_lines
      }.merge(attrs))

      if original.nil?
        ext_doc = create(:client_document, company: company, uploaded_by: org_admin, category: "filing_evidence", visible_to_client: false, scan_status: "clean")
        correction = f941x_service.attach_evidence!(
          correction: correction,
          field: "external_original",
          lock_version: correction.lock_version,
          client_document_id: ext_doc.id,
          external_original_reference: { original_filed_on: "2026-10-30", original_form_variant: "941", confirmation_number: "EXT-Q3", provider_label: "Prior Provider" }
        )
      end

      verified = f941x_service.verify_baseline!(
        correction: correction,
        lock_version: correction.lock_version,
        expected_baseline_fingerprint: Form941x::CorrectionService.baseline_fingerprint(correction)
      )
      reviewed = f941x_service.review!(correction: verified, lock_version: verified.lock_version)
      f941x_service.mark_ready!(correction: reviewed, lock_version: reviewed.lock_version)
    end

    it "atomically binds amendment_filing_record_id and moves status to filed, enforces duplicate/retry rules, and keeps irs_disposition pending across agency outcomes" do
      original = PayrollFilingRecord.create!(
        company: company, filing_type: "federal_941", tax_year: 2026, quarter: 3,
        status: "accepted", submitted_at: Time.utc(2026, 10, 30, 2, 0, 0),
        confirmation_number: "MEF-Q3-ORIG", source_fingerprint: "a" * 64
      )
      correction = ready_form_941x(original: original)

      # First submission atomically links and moves status to filed
      submit_event = record_event(
        event_type: "submitted",
        filing_type: "federal_941",
        quarter: 3,
        filing_kind: "amendment",
        amendment_track: "adjustment",
        expected_head_id: original.id,
        expected_effective_baseline_id: original.id,
        correction_record_type: "Form941xCorrection",
        correction_record_id: correction.id,
        notes: "Submitted Form 941-X Q3 #1 via MeF"
      )
      filing_1 = submit_event.payroll_filing_record
      expect(correction.reload).to have_attributes(
        status: "filed",
        amendment_filing_record_id: filing_1.id,
        irs_disposition: "pending"
      )

      # Duplicate submitted refused with Conflict while active filing exists
      expect do
        record_event(
          event_type: "submitted",
          filing_type: "federal_941",
          quarter: 3,
          filing_kind: "amendment",
          amendment_track: "adjustment",
          expected_head_id: filing_1.id,
          expected_effective_baseline_id: original.id,
          correction_record_type: "Form941xCorrection",
          correction_record_id: correction.id,
          notes: "Duplicate attempt"
        )
      end.to raise_error(described_class::Conflict, /already has an active amendment filing record/)

      # Record rejection outcome on linked filing record: irs_disposition remains pending!
      record_event(
        event_type: "rejected",
        filing_type: "federal_941",
        quarter: 3,
        filing_kind: "amendment",
        amendment_track: "adjustment",
        filing_record_id: filing_1.id,
        expected_head_id: filing_1.id,
        expected_effective_baseline_id: original.id,
        occurred_at: (Time.current + 1.minute).iso8601,
        notes: "MeF schema mismatch"
      )
      expect(filing_1.reload.status).to eq("rejected")
      expect(correction.reload.irs_disposition).to eq("pending")

      # Calling submitted instead of resubmitted on rejected filing raises Error (422)
      expect do
        record_event(
          event_type: "submitted",
          filing_type: "federal_941",
          quarter: 3,
          filing_kind: "amendment",
          amendment_track: "adjustment",
          expected_head_id: filing_1.id,
          expected_effective_baseline_id: original.id,
          correction_record_type: "Form941xCorrection",
          correction_record_id: correction.id,
          occurred_at: (Time.current + 2.minutes).iso8601,
          notes: "Wrong event type"
        )
      end.to raise_error(described_class::Error, /event_type 'resubmitted'/)

      # Resubmitted creates replacement filing and re-binds correction.amendment_filing_record_id
      retry_event = record_event(
        event_type: "resubmitted",
        filing_type: "federal_941",
        quarter: 3,
        filing_kind: "amendment",
        amendment_track: "adjustment",
        filing_record_id: filing_1.id,
        expected_head_id: filing_1.id,
        expected_effective_baseline_id: original.id,
        correction_record_type: "Form941xCorrection",
        correction_record_id: correction.id,
        occurred_at: (Time.current + 2.minutes).iso8601,
        notes: "Resubmitted after fixing transmission header"
      )
      filing_2 = retry_event.payroll_filing_record
      expect(filing_2.sequence_number).to eq(2)
      expect(correction.reload).to have_attributes(
        status: "filed",
        amendment_filing_record_id: filing_2.id,
        irs_disposition: "pending"
      )

      # Recording accepted outcome does NOT release irs_disposition hold
      record_event(
        event_type: "accepted",
        filing_type: "federal_941",
        quarter: 3,
        filing_kind: "amendment",
        amendment_track: "adjustment",
        filing_record_id: filing_2.id,
        expected_head_id: filing_2.id,
        expected_effective_baseline_id: original.id,
        occurred_at: (Time.current + 3.minutes).iso8601,
        notes: "MeF acknowledged receipt"
      )
      expect(filing_2.reload.status).to eq("accepted")
      expect(correction.reload.irs_disposition).to eq("pending")
    end

    it "supports external-original Form 941-X binding and refuses fingerprint drift, voided W-2c batch, and late submission-date shifts" do
      batch = W2cCorrectionBatch.create!(company: company, tax_year: 2026, sequence_number: 1,
        target_agencies: %w[ssa drt], reason_summary: "Bonus correction")
      correction = ready_form_941x(
        original: nil,
        linked_w2c_batch_id: batch.id,
        amended_schedule_b: { "depositor_schedule" => "semiweekly" },
        cawr_w2_certification: {
          "line_3_certified" => true,
          "discrepancy_explanation" => "Batch tracks separate wage adjustment."
        }
      )

      # Fingerprint drift -> Conflict (409)
      correction.update_columns(part4_explanation: "Tampered text")
      expect do
        record_event(
          event_type: "submitted",
          filing_type: "federal_941",
          quarter: 3,
          filing_kind: "amendment",
          amendment_track: "adjustment",
          correction_record_type: "Form941xCorrection",
          correction_record_id: correction.id,
          notes: "Should fail on drift"
        )
      end.to raise_error(described_class::Conflict, /inputs changed/)
      correction.update_columns(part4_explanation: "Omitted bonus wages corrected.")

      # Voided linked W-2c batch -> Conflict (409)
      batch.update_columns(status: "voided")
      expect do
        record_event(
          event_type: "submitted",
          filing_type: "federal_941",
          quarter: 3,
          filing_kind: "amendment",
          amendment_track: "adjustment",
          correction_record_type: "Form941xCorrection",
          correction_record_id: correction.id,
          notes: "Should fail on voided W-2c"
        )
      end.to raise_error(described_class::Conflict, /linked W-2c correction batch was voided/)
      batch.update_columns(status: "draft")

      # Submission recorded AFTER discovery due date (2027-02-01) turns semiweekly timely increase late -> Error (422)
      travel_back
      travel_to(Time.utc(2027, 2, 10, 2, 0, 0))
      expect do
        record_event(
          event_type: "submitted",
          filing_type: "federal_941",
          quarter: 3,
          filing_kind: "amendment",
          amendment_track: "adjustment",
          correction_record_type: "Form941xCorrection",
          correction_record_id: correction.id,
          occurred_at: Time.current.iso8601,
          notes: "Filed late without Amended Schedule B"
        )
      end.to raise_error(described_class::Error, /cannot be filed on 2027-02-10.*Amended Schedule B/)
      travel_back
      travel_to(Time.utc(2026, 12, 10, 2, 0, 0))

      # Valid timely submission with derived external original succeeds atomically
      # First verify mismatched caller-supplied external_original_reference or external_original_document_id is refused (422)
      expect do
        record_event(
          event_type: "submitted",
          filing_type: "federal_941",
          quarter: 3,
          filing_kind: "amendment",
          amendment_track: "adjustment",
          correction_record_type: "Form941xCorrection",
          correction_record_id: correction.id,
          external_original_reference: {
            provider_label: "Different Provider B",
            confirmation_number: "EXT-OTHER",
            original_filed_on: "2026-10-15"
          },
          notes: "Should refuse mismatched external original"
        )
      end.to raise_error(described_class::Error, /does not match the Form 941-X correction's verified external original/)

      other_doc = create(:client_document, company: company, uploaded_by: org_admin, category: "filing_evidence", visible_to_client: false, scan_status: "clean")
      expect do
        record_event(
          event_type: "submitted",
          filing_type: "federal_941",
          quarter: 3,
          filing_kind: "amendment",
          amendment_track: "adjustment",
          correction_record_type: "Form941xCorrection",
          correction_record_id: correction.id,
          external_original_document_id: other_doc.id,
          notes: "Should refuse mismatched external document"
        )
      end.to raise_error(described_class::Error, /does not match the Form 941-X correction's verified external original document/)

      # Editing the linked W-2c batch after marking Form 941-X ready blocks submission with 409 Conflict!
      employee = create(:employee, company: company)
      W2cCorrectionItem.create!(
        company: company, w2c_correction_batch: batch, employee: employee, before_ssn: "123456789",
        before_values: W2c::Fields.empty_values.merge("first_name" => "Ana", "last_name" => "Reyes", "social_security_wages" => "10000.00", "social_security_tax_withheld" => "620.00"),
        after_values: W2c::Fields.empty_values.merge("first_name" => "Ana", "last_name" => "Reyes", "social_security_wages" => "10300.00", "social_security_tax_withheld" => "638.60")
      )
      expect do
        record_event(
          event_type: "submitted",
          filing_type: "federal_941",
          quarter: 3,
          filing_kind: "amendment",
          amendment_track: "adjustment",
          correction_record_type: "Form941xCorrection",
          correction_record_id: correction.id,
          notes: "Should fail when linked W-2c batch changed after readiness"
        )
      end.to raise_error(described_class::Conflict, /inputs changed/)

      # Re-confirm updated discrepancy, re-review, mark ready again, then matching external original binds cleanly
      reconfirmed = f941x_service.update!(correction: correction.reload, attributes: {
        lock_version: correction.lock_version,
        cawr_w2_certification: {
          "line_3_certified" => true,
          "discrepancy_explanation" => "Reviewed updated $700 discrepancy."
        }
      })
      re_reviewed = f941x_service.review!(correction: reconfirmed, lock_version: reconfirmed.lock_version)
      correction = f941x_service.mark_ready!(correction: re_reviewed, lock_version: re_reviewed.lock_version)

      event = record_event(
        event_type: "submitted",
        filing_type: "federal_941",
        quarter: 3,
        filing_kind: "amendment",
        amendment_track: "adjustment",
        correction_record_type: "Form941xCorrection",
        correction_record_id: correction.id,
        notes: "Timely external-original submission"
      )
      expect(correction.reload).to have_attributes(status: "filed", amendment_filing_record_id: event.payroll_filing_record_id)
      expect(event.payroll_filing_record.external_original_reference).to include(
        "original_filed_on" => "2026-10-30",
        "confirmation_number" => "EXT-Q3",
        "provider_label" => "Prior Provider"
      )
      expect(event.payroll_filing_record.external_original_document_id).to eq(correction.external_original_document_id)
    end

    it "supports full end-to-end reopen_after_rejection -> add reconciled Schedule B -> re-review -> mark_ready -> resubmitted flow after discovery due date" do
      original = PayrollFilingRecord.create!(
        company: company, filing_type: "federal_941", tax_year: 2026, quarter: 3,
        status: "accepted", submitted_at: Time.utc(2026, 10, 30, 2, 0, 0),
        confirmation_number: "MEF-Q3-REOPEN", source_fingerprint: "a" * 64
      )
      # Timely semiweekly increase (discovery 2026-11-20 -> due 2027-02-01): Schedule B omitted on initial timely filing
      correction = ready_form_941x(
        original: original,
        discovery_date: "2026-11-20",
        amended_schedule_b: { "depositor_schedule" => "semiweekly" }
      )
      expect(correction.schedule_b_mode).to eq("omitted_timely_increase")

      # Refuse external_original_reference on an in-app-original Form 941-X
      expect do
        record_event(
          event_type: "submitted",
          filing_type: "federal_941",
          quarter: 3,
          filing_kind: "amendment",
          amendment_track: "adjustment",
          expected_head_id: original.id,
          expected_effective_baseline_id: original.id,
          correction_record_type: "Form941xCorrection",
          correction_record_id: correction.id,
          external_original_reference: {
            provider_label: "Bogus",
            confirmation_number: "BOGUS",
            original_filed_on: "2026-10-30"
          },
          notes: "Should refuse external ref for in-app original"
        )
      end.to raise_error(described_class::Error, /linked to an in-app original return/)

      # 1. Submit timely on 2026-12-10
      submit_event = record_event(
        event_type: "submitted",
        filing_type: "federal_941",
        quarter: 3,
        filing_kind: "amendment",
        amendment_track: "adjustment",
        expected_head_id: original.id,
        expected_effective_baseline_id: original.id,
        correction_record_type: "Form941xCorrection",
        correction_record_id: correction.id,
        notes: "Timely initial filing"
      )
      filing_1 = submit_event.payroll_filing_record

      # 2. Record rejection on filing_1
      record_event(
        event_type: "rejected",
        filing_type: "federal_941",
        quarter: 3,
        filing_kind: "amendment",
        amendment_track: "adjustment",
        filing_record_id: filing_1.id,
        expected_head_id: filing_1.id,
        expected_effective_baseline_id: original.id,
        occurred_at: (Time.current + 1.minute).iso8601,
        notes: "Rejected by MeF"
      )

      # 3. Advance clock past discovery due date (2027-02-01) -> now requires reconciled Amended Schedule B
      travel_back
      travel_to(Time.utc(2027, 2, 10, 2, 0, 0))

      expect do
        record_event(
          event_type: "resubmitted",
          filing_type: "federal_941",
          quarter: 3,
          filing_kind: "amendment",
          amendment_track: "adjustment",
          filing_record_id: filing_1.id,
          expected_head_id: filing_1.id,
          expected_effective_baseline_id: original.id,
          correction_record_type: "Form941xCorrection",
          correction_record_id: correction.id,
          occurred_at: Time.current.iso8601,
          notes: "Direct retry without Schedule B must fail"
        )
      end.to raise_error(described_class::Error, /cannot be filed on 2027-02-10.*Amended Schedule B/)

      # 4. Reopen after rejection -> back to draft while keeping filing_1 bound and hold intact
      reopened = f941x_service.reopen_after_rejection!(
        correction: correction.reload,
        lock_version: correction.lock_version
      )
      expect(reopened).to have_attributes(status: "draft", amendment_filing_record_id: filing_1.id, irs_disposition: "pending")

      # Resubmission refused while still in draft
      expect do
        record_event(
          event_type: "resubmitted",
          filing_type: "federal_941",
          quarter: 3,
          filing_kind: "amendment",
          amendment_track: "adjustment",
          filing_record_id: filing_1.id,
          expected_head_id: filing_1.id,
          expected_effective_baseline_id: original.id,
          correction_record_type: "Form941xCorrection",
          correction_record_id: reopened.id,
          occurred_at: Time.current.iso8601,
          notes: "Retry while draft must fail"
        )
      end.to raise_error(described_class::Error, /ready Form 941-X correction record/)

      # 5. Update with reconciled Amended Schedule B, update CAWR for prior year 2026 -> review -> mark_ready
      updated = f941x_service.update!(correction: reopened, attributes: {
        lock_version: reopened.lock_version,
        cawr_w2_certification: {
          "line_3_certified" => true,
          "w2_status" => "w2_already_accurate",
          "w2c_required" => false,
          "explanation" => "Filed 2026 W-2s accurately reflected the bonus wages."
        },
        amended_schedule_b: {
          "depositor_schedule" => "semiweekly",
          "original_line_12_total_tax" => "10000.00",
          "daily_liabilities" => {
            "month_1" => { "15" => "3374.67" },
            "month_2" => { "15" => "3374.67" },
            "month_3" => { "15" => "3374.66" }
          }
        }
      })
      reviewed = f941x_service.review!(correction: updated, lock_version: updated.lock_version)
      ready_again = f941x_service.mark_ready!(correction: reviewed, lock_version: reviewed.lock_version)
      expect(ready_again).to have_attributes(
        status: "ready_to_file",
        amendment_filing_record_id: filing_1.id,
        schedule_b_mode: "reconciled_amended_schedule_b"
      )

      # 6. Resubmit succeeds and binds new filing_2!
      retry_event = record_event(
        event_type: "resubmitted",
        filing_type: "federal_941",
        quarter: 3,
        filing_kind: "amendment",
        amendment_track: "adjustment",
        filing_record_id: filing_1.id,
        expected_head_id: filing_1.id,
        expected_effective_baseline_id: original.id,
        correction_record_type: "Form941xCorrection",
        correction_record_id: ready_again.id,
        occurred_at: Time.current.iso8601,
        notes: "Resubmitted with reconciled Amended Schedule B"
      )
      filing_2 = retry_event.payroll_filing_record
      expect(filing_2.sequence_number).to eq(2)
      expect(filing_2.supersedes_filing_record_id).to eq(filing_1.id)
      expect(ready_again.reload).to have_attributes(
        status: "filed",
        amendment_filing_record_id: filing_2.id,
        irs_disposition: "pending"
      )
    end

    it "binds correction_group_id for paired Form 941-X siblings, refuses mismatches, runs adjustment & claim tracks concurrently, and validates MeF rejection metadata" do
      original = PayrollFilingRecord.create!(
        company: company, filing_type: "federal_941", tax_year: 2026, quarter: 3,
        status: "accepted", submitted_at: Time.utc(2026, 10, 30, 2, 0, 0),
        confirmation_number: "MEF-Q3-PAIRED", source_fingerprint: "a" * 64
      )
      paired_service = Form941x::PairedGroupService.new(actor: org_admin)
      group = paired_service.create_paired_group!(
        company: company,
        attributes: {
          tax_year: 2026,
          quarter: 3,
          original_filing_record_id: original.id,
          discovery_date: "2026-11-15",
          amended_schedule_b: { "depositor_schedule" => "monthly" },
          cawr_w2_certification: {
            "line_3_certified" => true,
            "w2_status" => "w2_not_yet_filed",
            "w2c_required" => false,
            "explanation" => "Current-year 2026 Forms W-2 not yet filed."
          },
          part4_explanation: "Mixed SS increase and Medicare decrease.",
          line_values: {
            "line_8_ss_wages" => { "corrected" => "11000.00", "previously_reported" => "10000.00" },
            "line_12_medicare_wages_tips" => { "corrected" => "9000.00", "previously_reported" => "10000.00" }
          },
          claim_attributes: {
            overreporting_recovery_kind: "paid_refund_or_credit",
            overpayment_paid_on: "2026-10-30",
            lookback_eligible_payment_total: "5000.00",
            part2_certifications: { "line_5a_repaid_or_reimbursed" => true }
          }
        }
      )

      ready_pair = [ group[:adjustment], group[:claim] ].map do |item|
        verified = f941x_service.verify_baseline!(
          correction: item.reload,
          lock_version: item.lock_version,
          expected_baseline_fingerprint: Form941x::CorrectionService.baseline_fingerprint(item)
        )
        reviewed = f941x_service.review!(correction: verified, lock_version: verified.lock_version)
        f941x_service.mark_ready!(correction: reviewed, lock_version: reviewed.lock_version)
      end
      adjustment, claim = ready_pair

      # Mismatched caller-supplied correction_group_id is refused with Error (422)
      expect do
        record_event(
          event_type: "submitted",
          filing_type: "federal_941",
          quarter: 3,
          filing_kind: "amendment",
          amendment_track: "adjustment",
          expected_head_id: original.id,
          expected_effective_baseline_id: original.id,
          correction_group_id: SecureRandom.uuid,
          correction_record_type: "Form941xCorrection",
          correction_record_id: adjustment.id,
          notes: "Wrong correction group ID"
        )
      end.to raise_error(described_class::Error, /correction_group_id does not match/)

      # Omitting correction_group_id binds directly from @locked_form_941x_correction.correction_group_id
      adj_submit = record_event(
        event_type: "submitted",
        filing_type: "federal_941",
        quarter: 3,
        filing_kind: "amendment",
        amendment_track: "adjustment",
        expected_head_id: original.id,
        expected_effective_baseline_id: original.id,
        correction_record_type: "Form941xCorrection",
        correction_record_id: adjustment.id,
        notes: "Submit paired Adjustment"
      )
      expect(adj_submit.payroll_filing_record.correction_group_id).to eq(group[:correction_group_id])

      # Concurrent Claim submission on "claim" track succeeds while Adjustment is still in-flight!
      claim_submit = record_event(
        event_type: "submitted",
        filing_type: "federal_941",
        quarter: 3,
        filing_kind: "amendment",
        amendment_track: "claim",
        expected_head_id: original.id,
        expected_effective_baseline_id: original.id,
        correction_group_id: group[:correction_group_id],
        correction_record_type: "Form941xCorrection",
        correction_record_id: claim.id,
        notes: "Submit paired Claim concurrently"
      )
      expect(claim_submit.payroll_filing_record.correction_group_id).to eq(group[:correction_group_id])

      # Invalid MeF rejection payloads are rejected cleanly
      expect do
        record_event(
          event_type: "rejected",
          filing_type: "federal_941",
          quarter: 3,
          filing_kind: "amendment",
          amendment_track: "adjustment",
          filing_record_id: adj_submit.payroll_filing_record_id,
          expected_head_id: adj_submit.payroll_filing_record_id,
          expected_effective_baseline_id: original.id,
          occurred_at: (Time.current + 1.minute).iso8601,
          notes: "MeF rejected",
          mef_processing_rejection: true,
          mef_submission_id: "",
          reject_codes: [ "F941X-001" ]
        )
      end.to raise_error(described_class::Error, /MeF submission ID is required/)

      expect do
        record_event(
          event_type: "rejected",
          filing_type: "federal_941",
          quarter: 3,
          filing_kind: "amendment",
          amendment_track: "adjustment",
          filing_record_id: adj_submit.payroll_filing_record_id,
          expected_head_id: adj_submit.payroll_filing_record_id,
          expected_effective_baseline_id: original.id,
          occurred_at: (Time.current + 1.minute).iso8601,
          notes: "MeF rejected",
          mef_processing_rejection: true,
          mef_submission_id: "MEF-001",
          rejected_at: "not-an-iso-timestamp",
          reject_codes: [ "F941X-001" ]
        )
      end.to raise_error(described_class::Error, /valid ISO-8601 timestamp/)

      expect do
        record_event(
          event_type: "rejected",
          filing_type: "federal_941",
          quarter: 3,
          filing_kind: "amendment",
          amendment_track: "adjustment",
          filing_record_id: adj_submit.payroll_filing_record_id,
          expected_head_id: adj_submit.payroll_filing_record_id,
          expected_effective_baseline_id: original.id,
          occurred_at: (Time.current + 1.minute).iso8601,
          notes: "MeF rejected",
          mef_processing_rejection: true,
          mef_submission_id: "MEF-001",
          reject_codes: [ 123 ]
        )
      end.to raise_error(described_class::Error, /array of strings/)

      # Valid confirmed MeF processing rejection persists structured metadata & honors idempotency
      idem_key = SecureRandom.uuid
      rej_time = (Time.current + 1.minute).utc.iso8601
      rej_doc = create(:client_document, company: company, uploaded_by: org_admin, category: "filing_evidence", visible_to_client: false, scan_status: "clean")
      rej_attrs = {
        event_type: "rejected",
        filing_type: "federal_941",
        tax_year: 2026,
        quarter: 3,
        filing_kind: "amendment",
        amendment_track: "adjustment",
        filing_record_id: adj_submit.payroll_filing_record_id,
        expected_head_id: adj_submit.payroll_filing_record_id,
        expected_effective_baseline_id: original.id,
        occurred_at: rej_time,
        reference_number: "MEF-REJ-77",
        preparer_name: "Staff Preparer",
        notes: "MeF schema reject",
        idempotency_key: idem_key,
        mef_processing_rejection: true,
        mef_submission_id: "MEF-SUB-77",
        rejected_at: rej_time,
        reject_codes: [ "F941X-001", "R0000-500" ]
      }
      rej_event = described_class.new(company: company, actor: org_admin, evidence_document: rej_doc, attributes: rej_attrs).call
      expect(rej_event.confirmed_mef_processing_rejection?).to be(true)
      expect(rej_event.mef_rejection_metadata).to include(
        "mef_processing_rejection" => true,
        "mef_submission_id" => "MEF-SUB-77",
        "reject_codes" => %w[F941X-001 R0000-500],
        "filing_record_id" => adj_submit.payroll_filing_record_id
      )

      # Exact idempotent replay returns same event; different mef_submission_id under same key conflicts (409)
      replay = described_class.new(company: company, actor: org_admin, evidence_document: rej_doc, attributes: rej_attrs)
      expect(replay.call.id).to eq(rej_event.id)
      expect(replay.replayed?).to be(true)

      expect do
        described_class.new(
          company: company, actor: org_admin, evidence_document: rej_doc,
          attributes: rej_attrs.merge(mef_submission_id: "MEF-SUB-DIFFERENT")
        ).call
      end.to raise_error(described_class::Conflict, /idempotency key/)
    end
  end

  describe "ChST same-day filing dates before 10:00 AM Guam time" do
    include ActiveSupport::Testing::TimeHelpers

    around { |example| travel_to(Time.utc(2026, 12, 6, 14, 5, 0)) { example.run } }

    it "accepts same-day date-only and naive ChST timestamps, preserves explicit offsets, and rejects Guam tomorrow" do
      packet = QuarterlyCompliancePacket.find_or_create_for!(company: company, year: 2026, quarter: 3, user: actor)
      packet.quarterly_compliance_tasks.update_all(status: "ready_to_file")
      expect(PayrollBusinessClock.today).to eq(Date.new(2026, 12, 7))

      # Date-only same-day Guam filing at 12:05 AM ChST (14:05 UTC Dec 6) succeeds
      date_only_key = SecureRandom.uuid
      date_only_doc = create(:client_document, company: company, uploaded_by: actor, category: "filing_evidence", visible_to_client: false, scan_status: "clean")
      date_only_attrs = {
        filing_type: "w1",
        tax_year: 2026,
        quarter: 3,
        event_type: "submitted",
        occurred_at: "2026-12-07",
        reference_number: "W1-CHST-DATE-ONLY",
        preparer_name: "Payroll Admin",
        signer_name: "Company Signer",
        idempotency_key: date_only_key
      }
      submit_event = described_class.new(company: company, actor: actor, evidence_document: date_only_doc, attributes: date_only_attrs).call
      expect(submit_event.occurred_at).to eq(Time.utc(2026, 12, 6, 14, 0, 0))

      # Idempotent replay for date-only input stays deterministic
      replay = described_class.new(company: company, actor: actor, evidence_document: date_only_doc, attributes: date_only_attrs)
      expect(replay.call.id).to eq(submit_event.id)
      expect(replay.replayed?).to be(true)

      # Naive local datetime at 12:05 AM ChST succeeds and stays idempotent
      naive_key = SecureRandom.uuid
      naive_doc = create(:client_document, company: company, uploaded_by: actor, category: "filing_evidence", visible_to_client: false, scan_status: "clean")
      naive_attrs = {
        filing_type: "w1",
        tax_year: 2026,
        quarter: 3,
        event_type: "accepted",
        occurred_at: "2026-12-07T00:05",
        reference_number: "W1-CHST-NAIVE",
        preparer_name: "Payroll Admin",
        idempotency_key: naive_key
      }
      accept_event = described_class.new(company: company, actor: actor, evidence_document: naive_doc, attributes: naive_attrs).call
      expect(accept_event.occurred_at).to eq(Time.utc(2026, 12, 6, 14, 5, 0))

      naive_replay = described_class.new(company: company, actor: actor, evidence_document: naive_doc, attributes: naive_attrs)
      expect(naive_replay.call.id).to eq(accept_event.id)
      expect(naive_replay.replayed?).to be(true)

      # Explicit non-Guam offset preserves its exact instant
      parsed_explicit = PayrollFilingEventRequestMatcher.parse_occurred_at("2026-12-06T09:05:00-05:00")
      expect(parsed_explicit.utc).to eq(Time.utc(2026, 12, 6, 14, 5, 0))

      # Tomorrow in Guam still fails with plain-English message
      expect do
        record_event(
          event_type: "correction_needed",
          quarter: 3,
          occurred_at: "2026-12-08",
          reference_number: "W1-CHST-TOMORROW",
          notes: "Future date must fail"
        )
      end.to raise_error(described_class::Error, "Filing date and time cannot be in the future")
    end

    it "allows same-day date-only follow-up after an earlier timed event or pre-deploy UTC-midnight event, while rejecting prior-day dates" do
      packet = QuarterlyCompliancePacket.find_or_create_for!(company: company, year: 2026, quarter: 3, user: actor)
      packet.quarterly_compliance_tasks.update_all(status: "ready_to_file")

      # Timed submission at 2026-12-07 00:03 ChST (2026-12-06 14:03 UTC)
      record_event(
        event_type: "submitted",
        quarter: 3,
        occurred_at: "2026-12-07T00:03:00+10:00",
        reference_number: "W1-TIMED-SAME-DAY",
        notes: "Timed submission"
      )

      # Same-day date-only rejection ("2026-12-07" -> 00:00 ChST) is clamped to previous_at so timeline stays monotonic
      reject_key = SecureRandom.uuid
      reject_doc = create(:client_document, company: company, uploaded_by: actor, category: "filing_evidence", visible_to_client: false, scan_status: "clean")
      reject_attrs = {
        filing_type: "w1",
        tax_year: 2026,
        quarter: 3,
        event_type: "rejected",
        occurred_at: "2026-12-07",
        reference_number: "W1-SAME-DAY-REJECT",
        preparer_name: "Payroll Admin",
        notes: "Date-only same-day rejection",
        idempotency_key: reject_key
      }
      same_day_reject = described_class.new(company: company, actor: actor, evidence_document: reject_doc, attributes: reject_attrs).call
      expect(same_day_reject.event_type).to eq("rejected")
      expect(same_day_reject.occurred_at).to eq(Time.utc(2026, 12, 6, 14, 3, 0))

      # Idempotent replay of the clamped same-day date-only event still succeeds
      reject_replay = described_class.new(company: company, actor: actor, evidence_document: reject_doc, attributes: reject_attrs)
      expect(reject_replay.call.id).to eq(same_day_reject.id)
      expect(reject_replay.replayed?).to be(true)

      # Prior-day date-only resubmission ("2026-12-06") is still rejected
      expect do
        record_event(
          event_type: "resubmitted",
          quarter: 3,
          occurred_at: "2026-12-06",
          reference_number: "W1-PRIOR-DAY-RESUB",
          notes: "Prior-day date must fail"
        )
      end.to raise_error(described_class::Error, "Filing date cannot be before the previous filing event")

      # Same-day date-only resubmission ("2026-12-07") after same-day rejection stays ordered last
      resub = record_event(
        event_type: "resubmitted",
        quarter: 3,
        occurred_at: "2026-12-07",
        reference_number: "W1-SAME-DAY-RESUB",
        notes: "Date-only same-day retry"
      )
      expect(resub.event_type).to eq("resubmitted")
      expect(resub.occurred_at).to eq(Time.utc(2026, 12, 6, 14, 3, 0))
      reloaded_events = same_day_reject.payroll_filing_record.reload.events
      expect(reloaded_events.map(&:event_type)).to eq(%w[submitted rejected resubmitted])
      expect(reloaded_events.last.evidence_document_id).to eq(resub.evidence_document_id)
    end

    it "allows same-day date-only outcome after a pre-deploy UTC-midnight event on that Guam calendar date" do
      # Simulate pre-deploy record submitted on 2026-08-01 stored as 2026-08-01T00:00:00Z (10:00 ChST)
      prior_record = PayrollFilingRecord.create!(
        company: company, filing_type: "swica", tax_year: 2026, quarter: 2,
        status: "submitted", submitted_at: Time.utc(2026, 8, 1, 0, 0, 0),
        confirmation_number: "SWICA-PREDEPLOY-UTC", source_fingerprint: "b" * 64
      )
      prior_doc = create(:client_document, company: company, uploaded_by: actor, category: "filing_evidence", visible_to_client: false, scan_status: "clean")
      PayrollFilingEvent.create!(
        company: company, payroll_filing_record: prior_record, recorded_by: actor,
        evidence_document: prior_doc, event_type: "submitted", from_status: nil, to_status: "submitted",
        occurred_at: Time.utc(2026, 8, 1, 0, 0, 0), reference_number: "SWICA-PREDEPLOY-UTC",
        preparer_name: "Payroll Admin", source_fingerprint: "b" * 64, idempotency_key: SecureRandom.uuid
      )

      outcome_event = record_event(
        filing_type: "swica",
        quarter: 2,
        event_type: "accepted",
        occurred_at: "2026-08-01",
        reference_number: "SWICA-SAME-DAY-ACC",
        notes: "Same-day acceptance after pre-deploy UTC midnight submission"
      )
      expect(outcome_event.event_type).to eq("accepted")
      expect(prior_record.reload.status).to eq("accepted")
      expect(prior_record.resolved_at).to eq(prior_record.submitted_at)
      expect(prior_record.events.map(&:event_type)).to eq(%w[submitted accepted])
    end

    it "preserves idempotent replay matching for pre-deploy timezone-naive UTC timestamps while rejecting mismatched offsets" do
      legacy_key = SecureRandom.uuid
      legacy_doc = create(:client_document, company: company, uploaded_by: actor, category: "filing_evidence", visible_to_client: false, scan_status: "clean")
      legacy_digest = "d" * 64
      legacy_record = PayrollFilingRecord.create!(
        company: company, filing_type: "swica", tax_year: 2026, quarter: 2,
        status: "submitted", submitted_at: Time.utc(2026, 8, 1, 12, 0, 0),
        confirmation_number: "SWICA-NAIVE-LEGACY", source_fingerprint: "c" * 64
      )
      legacy_event = PayrollFilingEvent.create!(
        company: company, payroll_filing_record: legacy_record, recorded_by: actor,
        evidence_document: legacy_doc, event_type: "submitted", from_status: nil, to_status: "submitted",
        occurred_at: Time.utc(2026, 8, 1, 12, 0, 0), reference_number: "SWICA-NAIVE-LEGACY",
        preparer_name: "Payroll Admin", signer_name: "Payroll Signer", source_fingerprint: "c" * 64,
        request_filing_kind: "original", request_evidence_digest: legacy_digest,
        request_occurred_at_omitted: false, idempotency_key: legacy_key
      )

      base_identity = { company_id: company.id, filing_type: "swica", tax_year: 2026, quarter: 2, agency: legacy_record.agency }
      base_attrs = {
        event_type: "submitted",
        reference_number: "SWICA-NAIVE-LEGACY",
        preparer_name: "Payroll Admin",
        signer_name: "Payroll Signer",
        occurred_at: "2026-08-01T12:00"
      }
      expect(PayrollFilingEventRequestMatcher.same_request?(event: legacy_event, identity: base_identity, attributes: base_attrs, uploaded_file_digest: legacy_digest)).to be(true)
      expect(PayrollFilingEventRequestMatcher.same_request?(event: legacy_event, identity: base_identity, attributes: base_attrs.merge(occurred_at: "2026-08-01T12:00+10:00"), uploaded_file_digest: legacy_digest)).to be(false)
    end
  end
end
