# frozen_string_literal: true

require "rails_helper"

RSpec.describe Form941xCorrection, type: :model do
  let!(:organization) { create(:organization, status: "active") }
  let!(:company) { create(:company, organization: organization) }
  let!(:other_company) { create(:company, organization: organization) }
  let!(:admin) { create(:user, role: :org_admin, organization: organization, company: company) }

  def build_correction(**attrs)
    described_class.new({ company: company, tax_year: 2026, quarter: 3, sequence_number: 1,
      process_type: "underreported", amendment_track: "adjustment" }.merge(attrs))
  end

  def raw_update(correction, sql_set)
    ApplicationRecord.transaction(requires_new: true) do
      ApplicationRecord.connection.execute("UPDATE form_941x_corrections SET #{sql_set} WHERE id = #{correction.id}")
    end
  end

  describe "database constraints" do
    it "aligns process type with amendment track and forbids voiding while pending" do
      correction = build_correction.tap(&:save!)

      expect { raw_update(correction, "amendment_track = 'claim'") }
        .to raise_error(ActiveRecord::StatementInvalid, /process_track_alignment/)
      expect { raw_update(correction, "status = 'voided'") }
        .to raise_error(ActiveRecord::StatementInvalid, /voided_requires_disposition/)
      expect { raw_update(correction, "irs_disposition = 'denied'") }
        .to raise_error(ActiveRecord::StatementInvalid, /terminal_requires_deltas/)
      expect { raw_update(correction, "irs_disposition = 'denied', verified_applied_deltas = '{\"line_8_ss_wages\": \"1.00\"}'") }
        .to raise_error(ActiveRecord::StatementInvalid, /zero_delta_dispositions/)
      expect { raw_update(correction, "manual_cpa_review_required = true, status = 'ready_to_file'") }
        .to raise_error(ActiveRecord::StatementInvalid, /ready_requires_no_cpa_review/)
    end

    it "refuses a single-statement local void of a filed or linked correction" do
      filed = build_correction(status: "filed").tap(&:save!)

      expect {
        raw_update(filed, "status = 'voided', irs_disposition = 'abandoned_unfiled', verified_applied_deltas = '{}', " \
          "irs_disposition_metadata = '{\"source\": \"local_void\"}'")
      }.to raise_error(ActiveRecord::StatementInvalid, /Filed Form 941-X corrections cannot be voided locally/)

      original = PayrollFilingRecord.create!(company: company, filing_type: "federal_941", tax_year: 2026, quarter: 3,
        status: "accepted", submitted_at: Time.current, confirmation_number: "MEF-Q3", source_fingerprint: "a" * 64)
      amendment = PayrollFilingRecord.create!(company: company, filing_type: "federal_941", tax_year: 2026, quarter: 3,
        filing_kind: "amendment", amendment_track: "claim", supersedes_filing_record: original,
        effective_baseline_filing_record: original, lineage_preserved: true,
        status: "submitted", submitted_at: Time.current, confirmation_number: "MEF-X", source_fingerprint: "b" * 64)
      linked = build_correction(quarter: 2, amendment_filing_record_id: amendment.id).tap(&:save!)
      expect {
        raw_update(linked, "status = 'voided', irs_disposition = 'abandoned_unfiled', verified_applied_deltas = '{}', " \
          "irs_disposition_metadata = '{\"source\": \"local_void\"}'")
      }.to raise_error(ActiveRecord::StatementInvalid, /cannot be voided locally/)
    end

    it "refuses a single-statement release of a filed correction without IRS disposition proof" do
      filed = build_correction(status: "filed").tap(&:save!)

      expect { raw_update(filed, "irs_disposition = 'applied_as_filed', verified_applied_deltas = '{}'") }
        .to raise_error(ActiveRecord::StatementInvalid, /need verified IRS disposition proof/)
      expect { raw_update(filed, "irs_disposition = 'denied', verified_applied_deltas = '{}', irs_disposition_metadata = '{}'") }
        .to raise_error(ActiveRecord::StatementInvalid, /need verified IRS disposition proof/)

      [
        '{"source": "local_void"}',
        '{"reference": "Letter 105C"}',
        '{"reference": {}, "note": "Checked the transcript"}',
        '{"reference": "  ", "note": "Checked the transcript"}',
        '{"reference": "Letter 105C", "note": ["Checked"]}',
        '{"reference": "Letter 105C", "notice_date": " "}'
      ].each do |metadata|
        expect { raw_update(filed, "irs_disposition = 'denied', verified_applied_deltas = '{}', irs_disposition_metadata = '#{metadata}'") }
          .to raise_error(ActiveRecord::CheckViolation, /need verified IRS disposition proof/), metadata
      end

      raw_update(filed, "irs_disposition = 'denied', verified_applied_deltas = '{}', " \
        "irs_disposition_metadata = '{\"reference\": \"Letter 105C\", \"notice_date\": \"2026-12-01\"}'")
      expect(filed.reload.irs_disposition).to eq("denied")
    end

    it "treats tab, newline, and other whitespace-only proof as blank" do
      filed = build_correction(status: "filed").tap(&:save!)

      [
        { "reference" => "\t", "note" => "\n" },
        { "reference" => "\r\n", "notice_date" => "\t" },
        { "reference" => "Letter 105C", "note" => "\f\v", "notice_date" => " \n" },
        { "reference" => " \t\n\r\f\v", "note" => "Checked the transcript" }
      ].each do |metadata|
        quoted = ApplicationRecord.connection.quote(metadata.to_json)
        expect { raw_update(filed, "irs_disposition = 'denied', verified_applied_deltas = '{}', irs_disposition_metadata = #{quoted}") }
          .to raise_error(ActiveRecord::CheckViolation, /need verified IRS disposition proof/), metadata.inspect
      end
      expect(filed.reload.irs_disposition).to eq("pending")
    end

    it "freezes a filed correction's identity and checks the notice date and unfiled proof on release" do
      filed = build_correction(status: "filed").tap(&:save!)

      expect { ApplicationRecord.transaction(requires_new: true) { filed.update_columns(quarter: 4) } }
        .to raise_error(ActiveRecord::CheckViolation, /Filed Form 941-X identity cannot be changed/)
      [ "tax_year = 2025", "company_id = #{other_company.id}",
        "process_type = 'overreported_claim', amendment_track = 'claim'" ].each do |change|
        expect { raw_update(filed, change) }.to raise_error(ActiveRecord::CheckViolation, /identity cannot be changed/), change
      end
      expect(filed.reload.quarter).to eq(3)

      [
        '{"reference": "MeF rejection", "notice_date": "invalid"}',
        '{"reference": "MeF rejection", "notice_date": "2026-12-01", "unfiled_confirmation": true}',
        '{"reference": "MeF rejection", "note": "MeF rejected it"}'
      ].each do |metadata|
        expect {
          raw_update(filed, "irs_disposition = 'abandoned_unfiled', verified_applied_deltas = '{}', irs_disposition_metadata = '#{metadata}'")
        }.to raise_error(ActiveRecord::CheckViolation, /need verified IRS disposition proof/), metadata
      end
      expect {
        raw_update(filed, "irs_disposition = 'denied', verified_applied_deltas = '{}', " \
          "irs_disposition_metadata = '{\"reference\": \"Letter 105C\", \"notice_date\": \"invalid\"}'")
      }.to raise_error(ActiveRecord::CheckViolation, /need verified IRS disposition proof/)

      raw_update(filed, "irs_disposition = 'abandoned_unfiled', verified_applied_deltas = '{}', irs_disposition_metadata = " \
        "'{\"reference\": \"MeF rejection\", \"unfiled_confirmation\": true, \"note\": \"MeF rejected it\"}'")
      expect(filed.reload.irs_disposition).to eq("abandoned_unfiled")
    end

    it "refuses a single-statement delete of a filed or amendment-linked correction" do
      filed = build_correction(status: "filed").tap(&:save!)
      draft = build_correction(quarter: 2).tap(&:save!)
      raw_delete = lambda do |correction|
        ApplicationRecord.transaction(requires_new: true) do
          ApplicationRecord.connection.execute("DELETE FROM form_941x_corrections WHERE id = #{correction.id}")
        end
      end

      expect { raw_delete.call(filed) }.to raise_error(ActiveRecord::CheckViolation, /Filed Form 941-X corrections cannot be deleted/)
      expect(described_class.exists?(filed.id)).to be(true)

      original = PayrollFilingRecord.create!(company: company, filing_type: "federal_941", tax_year: 2026, quarter: 1,
        status: "accepted", submitted_at: Time.current, confirmation_number: "MEF-Q1", source_fingerprint: "a" * 64)
      amendment = PayrollFilingRecord.create!(company: company, filing_type: "federal_941", tax_year: 2026, quarter: 1,
        filing_kind: "amendment", amendment_track: "adjustment", supersedes_filing_record: original,
        effective_baseline_filing_record: original, lineage_preserved: true,
        status: "submitted", submitted_at: Time.current, confirmation_number: "MEF-X1", source_fingerprint: "b" * 64)
      linked = build_correction(quarter: 1, amendment_filing_record_id: amendment.id).tap(&:save!)
      expect { raw_delete.call(linked) }.to raise_error(ActiveRecord::CheckViolation, /cannot be deleted/)

      raw_delete.call(draft)
      expect(described_class.exists?(draft.id)).to be(false)
    end

    it "keeps tenant foreign keys on filing records, evidence documents, and paired corrections" do
      correction = build_correction.tap(&:save!)
      foreign_document = create(:client_document, company: other_company, uploaded_by: admin, scan_status: "clean")
      foreign_correction = build_correction(company: other_company).tap(&:save!)

      expect { raw_update(correction, "external_original_document_id = #{foreign_document.id}") }
        .to raise_error(ActiveRecord::InvalidForeignKey, /fk_form_941x_corrections_external_document_tenant/)
      expect { raw_update(correction, "statute_extension_document_id = #{foreign_document.id}") }
        .to raise_error(ActiveRecord::InvalidForeignKey, /fk_form_941x_corrections_statute_document_tenant/)
      expect { raw_update(correction, "paired_941x_correction_id = #{foreign_correction.id}") }
        .to raise_error(ActiveRecord::InvalidForeignKey, /fk_form_941x_corrections_paired_tenant/)
    end

    it "refuses archived or blocked evidence documents and marks linked proof as retained" do
      correction = build_correction.tap(&:save!)
      archived = create(:client_document, company: company, uploaded_by: admin, scan_status: "clean", archived_at: Time.current)
      infected = create(:client_document, company: company, uploaded_by: admin, scan_status: "infected")
      clean = create(:client_document, company: company, uploaded_by: admin, scan_status: "clean")

      expect { raw_update(correction, "external_original_document_id = #{archived.id}") }
        .to raise_error(ActiveRecord::StatementInvalid, /active and unarchived/)
      expect { raw_update(correction, "statute_extension_document_id = #{infected.id}") }
        .to raise_error(ActiveRecord::StatementInvalid, /blocked scan status/)
      raw_update(correction, "external_original_document_id = #{clean.id}")
      expect(clean.reload.evidence_retained).to be(true)
    end
  end

  describe "quarter overlap hold" do
    it "allows only one pending correction per quarter regardless of track" do
      build_correction.save!

      expect { build_correction(sequence_number: 2, process_type: "overreported_claim", amendment_track: "claim").save! }
        .to raise_error(ActiveRecord::StatementInvalid, /already pending IRS disposition/)
      expect { build_correction(sequence_number: 2, quarter: 2).save! }.not_to raise_error
      expect { build_correction(company: other_company).save! }.not_to raise_error
    end

    it "keeps the partial unique index keyed on pending IRS disposition, not status" do
      index = ApplicationRecord.connection.indexes(:form_941x_corrections).find { |i| i.name == "idx_form_941x_corrections_pending_quarter_track" }

      expect(index.unique).to be(true)
      expect(index.columns).to eq(%w[company_id tax_year quarter amendment_track])
      expect(index.where).to eq("((irs_disposition)::text = 'pending'::text)")
    end

    it "is paired-ready: one sibling per track may share a correction group" do
      group = SecureRandom.uuid
      build_correction(correction_group_id: group).save!

      expect { build_correction(sequence_number: 2, process_type: "overreported_claim", amendment_track: "claim", correction_group_id: group).save! }
        .not_to raise_error
      expect { build_correction(sequence_number: 3, process_type: "overreported_claim", amendment_track: "claim", correction_group_id: group).save! }
        .to raise_error(ActiveRecord::StatementInvalid)
      expect { build_correction(sequence_number: 3, correction_group_id: SecureRandom.uuid, quarter: 3).save! }
        .to raise_error(ActiveRecord::StatementInvalid, /already pending/)
    end

    it "releases the quarter once a correction reaches a terminal disposition" do
      first = build_correction.tap(&:save!)
      first.update!(status: "voided", irs_disposition: "abandoned_unfiled", verified_applied_deltas: {})

      expect { build_correction(sequence_number: 2, process_type: "overreported_claim", amendment_track: "claim").save! }
        .not_to raise_error
    end

    it "takes no advisory lock for routine edits of a pending draft" do
      correction = build_correction.tap(&:save!)
      count_locks = -> { ApplicationRecord.connection.select_value("SELECT count(*) FROM pg_locks WHERE locktype = 'advisory' AND pid = pg_backend_pid()") }
      ApplicationRecord.transaction(requires_new: true) do
        expect { correction.update!(part4_explanation: "Routine edit") }.not_to change(&count_locks)
        expect { correction.update!(quarter: 2) }.to change(&count_locks).by(1)
      end
    end
  end

  describe ".ready_for_filing_amendment?" do
    it "returns true for a verified ready/filed pending correction with current inputs_fingerprint and false on drift or gates" do
      args = { filing_type: "federal_941", tax_year: 2026, quarter: 3, agency: "", amendment_track: "adjustment" }
      correction = build_correction(
        status: "ready_to_file",
        baseline_verified_at: Time.current,
        schedule_b_mode: "not_applicable_monthly",
        amended_schedule_b: { "depositor_schedule" => "monthly" },
        cawr_w2_certification: { "line_3_certified" => true, "w2c_required" => false, "explanation" => "Current year." },
        part4_explanation: "Omitted bonus wages."
      )
      correction.inputs_fingerprint = correction.compute_inputs_fingerprint
      correction.save!

      expect(described_class.ready_for_filing_amendment?(correction, **args)).to be(true)
      expect(described_class.ready_for_filing_amendment?(correction, **args.merge(amendment_track: "claim"))).to be(false)
      expect(described_class.ready_for_filing_amendment?(correction, **args.merge(quarter: 2))).to be(false)
      expect(described_class.ready_for_filing_amendment?(correction, **args.merge(filing_type: "w1"))).to be(false)

      # Fingerprint drift rejects readiness
      correction.update_columns(part4_explanation: "Edited outside workflow")
      expect(described_class.ready_for_filing_amendment?(correction.reload, **args)).to be(false)

      # Refresh fingerprint, then verify CPA review and missing baseline reject readiness
      correction.update_columns(inputs_fingerprint: correction.compute_inputs_fingerprint)
      expect(described_class.ready_for_filing_amendment?(correction.reload, **args)).to be(true)

      correction.update_columns(baseline_verified_at: nil)
      expect(described_class.ready_for_filing_amendment?(correction.reload, **args)).to be(false)

      correction.update_columns(baseline_verified_at: Time.current, status: "draft")
      expect(described_class.ready_for_filing_amendment?(correction.reload, **args)).to be(false)
    end

    it "changes compute_inputs_fingerprint when Schedule B, Part 2, CAWR, linked W-2c, or Part 4 changes" do
      correction = build_correction(
        schedule_b_mode: "not_applicable_monthly",
        amended_schedule_b: { "depositor_schedule" => "monthly" },
        part2_certifications: {},
        cawr_w2_certification: { "line_3_certified" => true, "w2c_required" => false, "explanation" => "Current year." },
        part4_explanation: "Initial explanation."
      )
      base_fp = correction.compute_inputs_fingerprint

      [
        { schedule_b_mode: "omitted_timely_increase" },
        { amended_schedule_b: { "depositor_schedule" => "semiweekly" } },
        { part2_certifications: { "line_4b_employer_share_only" => true } },
        { cawr_w2_certification: { "line_3_certified" => true, "w2c_required" => true, "explanation" => "External." } },
        { linked_w2c_batch_id: 99 },
        { part4_explanation: "Changed explanation." }
      ].each do |change|
        candidate = correction.dup
        candidate.assign_attributes(change)
        expect(candidate.compute_inputs_fingerprint).not_to eq(base_fp), "Expected fingerprint change for #{change.keys.first}"
      end
    end
  end

  describe ".normalize_category_key" do
    it "resolves case, spacing, and punctuation to one key" do
      expect(%w[ss_wages SS_WAGES].map { |raw| described_class.normalize_category_key(raw) }).to eq(%w[ss_wages ss_wages])
      expect(described_class.normalize_category_key("  SS Wages! ")).to eq("ss_wages")
      expect(described_class.normalize_category_key("  ")).to be_nil
    end
  end

  describe "local void eligibility" do
    it "allows local void only before submission" do
      correction = build_correction.tap(&:save!)
      expect(correction.locally_voidable?).to be(true)

      correction.status = "filed"
      expect(correction.locally_voidable?).to be(false)
      expect(correction.disposition_recordable?).to be(true)
    end

    it "invalidates compute_inputs_fingerprint when a linked W-2c batch item is edited and allows DB reopen-after-rejection without allowing void or identity mutation" do
      employee = create(:employee, company: company)
      batch = W2cCorrectionBatch.create!(
        company: company, tax_year: 2026, sequence_number: 1,
        target_agencies: %w[ssa drt], reason_summary: "Q3 FICA fix"
      )
      item = W2cCorrectionItem.create!(
        company: company, w2c_correction_batch: batch, employee: employee, before_ssn: "123456789",
        before_values: W2c::Fields.empty_values.merge("first_name" => "Ana", "last_name" => "Reyes", "social_security_wages" => "10000.00", "social_security_tax_withheld" => "620.00"),
        after_values: W2c::Fields.empty_values.merge("first_name" => "Ana", "last_name" => "Reyes", "social_security_wages" => "11000.00", "social_security_tax_withheld" => "682.00")
      )
      correction = build_correction(
        status: "ready_to_file",
        baseline_verified_at: Time.current,
        linked_w2c_batch_id: batch.id
      )
      correction.inputs_fingerprint = correction.compute_inputs_fingerprint
      correction.save!
      args = { filing_type: "federal_941", tax_year: 2026, quarter: 3, agency: "", amendment_track: "adjustment" }
      expect(described_class.ready_for_filing_amendment?(correction.reload, **args)).to be(true)

      # Editing linked W-2c batch invalidates fingerprint immediately
      item.update!(after_values: item.after_values.merge("social_security_wages" => "12000.00", "social_security_tax_withheld" => "744.00"))
      expect(described_class.ready_for_filing_amendment?(correction.reload, **args)).to be(false)

      # DB trigger guard_form_941x_filed_corrections allows status 'filed' -> 'draft' while keeping amendment_filing_record_id
      rejected_filing = PayrollFilingRecord.create!(
        company: company, filing_type: "federal_941", filing_kind: "amendment", amendment_track: "adjustment",
        tax_year: 2026, quarter: 3, sequence_number: 1, status: "rejected",
        submitted_at: Time.current, resolved_at: Time.current, confirmation_number: "MEF-REJ-1",
        source_fingerprint: "e" * 64, external_original_reference: { "provider_label" => "Prior", "confirmation_number" => "EXT", "original_filed_on" => "2026-10-30" },
        lineage_preserved: true
      )
      correction.update_columns(status: "filed", amendment_filing_record_id: rejected_filing.id)
      expect(correction.reload.reopenable_after_rejection?).to be(true)
      expect(correction.locally_voidable?).to be(false)

      correction.update!(status: "draft")
      expect(correction.reload).to have_attributes(status: "draft", amendment_filing_record_id: rejected_filing.id, irs_disposition: "pending")
      expect(correction.editable?).to be(true)
      expect(correction.locally_voidable?).to be(false)

      # Trigger STILL forbids voided, identity/process_type mutation, and DELETE once amendment_filing_record_id is bound
      expect {
        ActiveRecord::Base.transaction(requires_new: true) { correction.update_columns(status: "voided") }
      }.to raise_error(ActiveRecord::StatementInvalid, /cannot be voided locally/)
      expect {
        ActiveRecord::Base.transaction(requires_new: true) { correction.update_columns(process_type: "overreported_adjustment") }
      }.to raise_error(ActiveRecord::StatementInvalid, /identity cannot be changed/)
      expect {
        ActiveRecord::Base.transaction(requires_new: true) { correction.delete }
      }.to raise_error(ActiveRecord::StatementInvalid, /cannot be deleted/)
    end

    it "keeps compute_inputs_fingerprint stable when a linked W-2c batch advances from ready_to_file to filed, but changes it if voided" do
      employee = create(:employee, company: company, department: nil)
      batch = W2cCorrectionBatch.create!(
        company: company,
        tax_year: 2026,
        sequence_number: 1,
        target_agencies: %w[ssa],
        status: "draft",
        reason_summary: "FICA adjustment",
        ssa_submission_channel: "bso_direct_entry",
        ssa_external_original_reference: w2c_external_reference
      )
      W2cCorrectionItem.create!(
        company: company,
        w2c_correction_batch: batch,
        employee: employee,
        before_ssn: "123456789",
        before_values: w2c_values(social_security_wages: "50000.00"),
        after_values: w2c_values(social_security_wages: "51000.00")
      )
      batch.update!(
        status: "ready_to_file",
        baseline_verified_at: Time.current,
        baseline_verified_by: admin,
        reviewed_at: Time.current,
        reviewed_by: admin,
        ssa_original_complete_verified: true,
        ssa_original_complete_metadata: { "verified_on" => "2026-02-05", "reference_or_note" => "BSO" },
        inputs_fingerprint: batch.reload.compute_inputs_fingerprint
      )
      correction = build_correction(linked_w2c_batch_id: batch.id).tap(&:save!)
      ready_fp = correction.compute_inputs_fingerprint

      batch.update!(status: "filed")
      expect(correction.reload.compute_inputs_fingerprint).to eq(ready_fp)

      other_batch = W2cCorrectionBatch.create!(
        company: company,
        tax_year: 2026,
        sequence_number: 2,
        target_agencies: %w[ssa],
        status: "draft",
        reason_summary: "Second batch",
        ssa_submission_channel: "bso_direct_entry",
        ssa_external_original_reference: w2c_external_reference
      )
      other_correction = build_correction(quarter: 2, linked_w2c_batch_id: other_batch.id).tap(&:save!)
      draft_fp = other_correction.compute_inputs_fingerprint
      other_batch.update!(status: "voided")
      expect(other_correction.reload.compute_inputs_fingerprint).not_to eq(draft_fp)
    end
  end
end

RSpec.describe "Form 941-X quarter hold concurrency", :postgres_concurrency do
  self.use_transactional_tests = false

  before do
    @token = SecureRandom.hex(4)
    @organization = create(:organization, slug: "f941x-hold-#{@token}")
    @company = create(:company, organization: @organization, name: "Hold Race Co #{@token}")
  end

  after do
    Form941xCorrection.where(company_id: @company.id).delete_all
    Organization.where(id: @organization.id).update_all(primary_company_id: nil)
    FinanceBook.where(organization_id: @organization.id).delete_all
    Company.where(id: @company.id).delete_all
    Organization.where(id: @organization.id).delete_all
  end

  it "lets exactly one of two racing inserts (Adjustment vs Claim) hold the quarter" do
    ready = Queue.new
    go = Queue.new
    attempts = [ %w[underreported adjustment 1], %w[overreported_claim claim 2] ].map do |process_type, track, sequence|
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          ActiveRecord::Base.transaction do
            ready << true
            go.pop
            Form941xCorrection.create!(company_id: @company.id, tax_year: 2026, quarter: 4, sequence_number: sequence.to_i,
              process_type: process_type, amendment_track: track)
            sleep 0.2 # hold the advisory lock so the sibling must wait for this commit
          end
          :held
        rescue ActiveRecord::StatementInvalid => e
          e.message
        end
      end
    end
    2.times { Timeout.timeout(10) { ready.pop } }
    2.times { go << true }
    outcomes = attempts.map { |thread| Timeout.timeout(15) { thread.value } }

    expect(outcomes.count(:held)).to eq(1)
    expect(outcomes.grep(String).join).to include("already pending IRS disposition")
    expect(Form941xCorrection.where(company_id: @company.id, irs_disposition: "pending").count).to eq(1)
  end
end
