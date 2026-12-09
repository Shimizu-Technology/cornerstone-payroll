# frozen_string_literal: true

require "rails_helper"

RSpec.describe PayrollFilingRecord do
  let(:company) { create(:company) }

  def filing(agency: "ssa", **extra)
    described_class.new(
      company: company,
      filing_type: "w2_gu_w3_ss",
      tax_year: 2026,
      agency: agency,
      status: "submitted",
      submitted_at: Time.current,
      confirmation_number: "WFID",
      source_fingerprint: "a" * 64,
      **extra
    )
  end

  def quarterly_filing(**extra)
    described_class.new(
      company: company,
      filing_type: "w1",
      tax_year: 2026,
      quarter: 3,
      agency: "",
      status: "submitted",
      submitted_at: Time.current,
      confirmation_number: "W1-CONF-1",
      source_fingerprint: "a" * 64,
      **extra
    )
  end

  it "permits one W-2 submission per agency and preserves unassigned history" do
    %w[ssa drt legacy].each { |agency| filing(agency: agency).save! }
    expect(filing(agency: "ssa")).not_to be_valid
    expect(filing(agency: "drt", tax_year: 2025)).to be_valid
  end

  it "limits 1099s to DRT and leaves quarterly identity unchanged" do
    expect(filing(agency: "ssa", filing_type: "form_1099_nec")).not_to be_valid
    expect(filing(agency: "drt", filing_type: "form_1099_nec")).to be_valid
    expect(filing(agency: "ssa", filing_type: "w1", quarter: 1)).not_to be_valid
    expect(filing(agency: "", filing_type: "w1", quarter: 1)).to be_valid
  end

  describe "lineage constraints, composite tenant FKs, and partial unique indexes" do
    it "enforces check constraints at both model and database layers" do
      base = quarterly_filing(lineage_preserved: true)
      base.save!

      expect(quarterly_filing(filing_kind: "invalid", sequence_number: 2, lineage_preserved: true)).not_to be_valid
      expect(quarterly_filing(sequence_number: 0, lineage_preserved: true)).not_to be_valid

      # Use rejected candidates to avoid active-original uniqueness collision with `base`
      missing_parent = quarterly_filing(sequence_number: 2, status: "rejected", lineage_preserved: true)
      expect(missing_parent).not_to be_valid
      expect(missing_parent.errors[:supersedes_filing_record_id]).to include("must be present for replacement originals")

      unpreserved_replacement = quarterly_filing(sequence_number: 2, status: "rejected", supersedes_filing_record: base, lineage_preserved: false)
      expect(unpreserved_replacement).not_to be_valid
      expect(unpreserved_replacement.errors[:lineage_preserved]).to include("must be true for amendments and replacement originals")

      expect(quarterly_filing(filing_kind: "amendment", lineage_preserved: true)).not_to be_valid # missing parent or external ref
      expect(quarterly_filing(filing_kind: "amendment", supersedes_filing_record: base, lineage_preserved: true, amendment_track: "adjustment")).not_to be_valid # w1 cannot have amendment_track

      # Direct SQL check constraints
      expect do
        ApplicationRecord.transaction(requires_new: true) do
          described_class.connection.execute(
            ApplicationRecord.sanitize_sql_array([
              "INSERT INTO payroll_filing_records (company_id, filing_type, tax_year, quarter, agency, filing_kind, sequence_number, amendment_track, lineage_preserved, status, submitted_at, confirmation_number, source_fingerprint, source_snapshot, created_at, updated_at) VALUES (?, 'w1', 2026, 4, '', 'original', 2, '', true, 'submitted', NOW(), 'CONF', ?, '{}', NOW(), NOW())",
              company.id,
              "b" * 64
            ])
          )
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /payroll_filing_records_replacement_original_parent/)

      expect do
        ApplicationRecord.transaction(requires_new: true) do
          described_class.connection.execute(
            ApplicationRecord.sanitize_sql_array([
              "INSERT INTO payroll_filing_records (company_id, filing_type, tax_year, quarter, agency, filing_kind, sequence_number, amendment_track, lineage_preserved, status, submitted_at, confirmation_number, source_fingerprint, source_snapshot, created_at, updated_at) VALUES (?, 'w1', 2026, 4, '', 'amendment', 1, '', true, 'submitted', NOW(), 'CONF', ?, '{}', NOW(), NOW())",
              company.id,
              "b" * 64
            ])
          )
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /payroll_filing_records_amendment_origin/)

      expect do
        ApplicationRecord.transaction(requires_new: true) do
          described_class.connection.execute(
            ApplicationRecord.sanitize_sql_array([
              "INSERT INTO payroll_filing_records (company_id, filing_type, tax_year, quarter, agency, filing_kind, sequence_number, amendment_track, lineage_preserved, supersedes_filing_record_id, status, submitted_at, confirmation_number, source_fingerprint, source_snapshot, created_at, updated_at) VALUES (?, 'w1', 2026, 3, '', 'original', 2, '', false, ?, 'submitted', NOW(), 'CONF', ?, '{}', NOW(), NOW())",
              company.id,
              base.id,
              "b" * 64
            ])
          )
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /payroll_filing_records_lineage_preserved_required/)

      # Tightened check constraint blocks inserting a superseded sequence-1 original with lineage_preserved = false
      expect do
        ApplicationRecord.transaction(requires_new: true) do
          described_class.connection.execute(
            ApplicationRecord.sanitize_sql_array([
              "INSERT INTO payroll_filing_records (company_id, filing_type, tax_year, quarter, agency, filing_kind, sequence_number, amendment_track, lineage_preserved, superseded_at, status, submitted_at, confirmation_number, source_fingerprint, source_snapshot, created_at, updated_at) VALUES (?, 'w1', 2026, 4, '', 'original', 1, '', false, NOW(), 'rejected', NOW(), 'CONF-SUP', ?, '{}', NOW(), NOW())",
              company.id,
              "b" * 64
            ])
          )
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /payroll_filing_records_lineage_preserved_required/)
    end

    it "requires a replacement original parent to share the exact filing identity at both model and database layers" do
      q2_original = quarterly_filing(quarter: 2, status: "rejected", resolved_at: 1.hour.ago, lineage_preserved: true)
      q2_original.save!

      cross_period_replacement = quarterly_filing(
        quarter: 3,
        sequence_number: 2,
        lineage_preserved: true,
        supersedes_filing_record: q2_original,
        confirmation_number: "W1-Q3-BAD-PARENT"
      )
      expect(cross_period_replacement).not_to be_valid
      expect(cross_period_replacement.errors[:supersedes_filing_record]).to include("must be an earlier original for the same filing identity")

      expect do
        ApplicationRecord.transaction(requires_new: true) do
          described_class.connection.execute(
            ApplicationRecord.sanitize_sql_array([
              "INSERT INTO payroll_filing_records (company_id, filing_type, tax_year, quarter, agency, filing_kind, sequence_number, amendment_track, lineage_preserved, supersedes_filing_record_id, status, submitted_at, confirmation_number, source_fingerprint, source_snapshot, created_at, updated_at) VALUES (?, 'w1', 2026, 3, '', 'original', 2, '', true, ?, 'submitted', NOW(), 'W1-Q3-SQL-BAD', ?, '{}', NOW(), NOW())",
              company.id,
              q2_original.id,
              "b" * 64
            ])
          )
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /Replacement original must supersede an earlier original for the same filing identity/)
    end

    it "requires a replacement original predecessor to be superseded and lineage-preserved at both model and database layers" do
      legacy_rejected = quarterly_filing(quarter: 2, status: "rejected", resolved_at: 1.hour.ago, lineage_preserved: false)
      legacy_rejected.save!

      un_superseded_replacement = quarterly_filing(
        quarter: 2,
        sequence_number: 2,
        lineage_preserved: true,
        supersedes_filing_record: legacy_rejected,
        confirmation_number: "W1-Q2-UNSUP-REPL"
      )
      expect(un_superseded_replacement).not_to be_valid
      expect(un_superseded_replacement.errors[:supersedes_filing_record]).to include("must be superseded with preserved lineage before replacement")

      expect do
        ApplicationRecord.transaction(requires_new: true) do
          described_class.connection.execute(
            ApplicationRecord.sanitize_sql_array([
              "INSERT INTO payroll_filing_records (company_id, filing_type, tax_year, quarter, agency, filing_kind, sequence_number, amendment_track, lineage_preserved, supersedes_filing_record_id, status, submitted_at, confirmation_number, source_fingerprint, source_snapshot, created_at, updated_at) VALUES (?, 'w1', 2026, 2, '', 'original', 2, '', true, ?, 'submitted', NOW(), 'W1-Q2-SQL-UNSUP', ?, '{}', NOW(), NOW())",
              company.id,
              legacy_rejected.id,
              "b" * 64
            ])
          )
          described_class.connection.execute("SET CONSTRAINTS payroll_filing_records_supersession_replacement IMMEDIATE")
        end
      end.to raise_error(ActiveRecord::StatementInvalid) do |error|
        expect(error.cause).to be_a(PG::CheckViolation)
        expect(error.message).to match(/Replacement original requires a superseded, lineage-preserved predecessor for the same filing identity/)
      end
    end

    it "blocks mutating identity columns on an unpreserved parent once referenced by an amendment or replacement child" do
      legacy_parent = quarterly_filing(quarter: 2, status: "accepted", resolved_at: 2.hours.ago, lineage_preserved: false)
      legacy_parent.save!

      described_class.create!(
        company: company,
        filing_type: "w1",
        tax_year: 2026,
        quarter: 2,
        filing_kind: "amendment",
        sequence_number: 1,
        lineage_preserved: true,
        supersedes_filing_record: legacy_parent,
        effective_baseline_filing_record: legacy_parent,
        status: "submitted",
        submitted_at: 1.hour.ago,
        confirmation_number: "W1-Q2-AMEND-CHILD",
        source_fingerprint: "c" * 64
      )

      expect(legacy_parent.update(quarter: 3)).to be(false)
      expect(legacy_parent.errors[:base]).to include("Filing record identity cannot change once referenced by a replacement or amendment")
      legacy_parent.reload

      expect do
        ApplicationRecord.transaction(requires_new: true) do
          described_class.where(id: legacy_parent.id).update_all(quarter: 3)
        end
      end.to raise_error(ActiveRecord::StatementInvalid) do |error|
        expect(error.cause).to be_a(PG::CheckViolation)
        expect(error.message).to match(/Filing record identity cannot change once referenced by a replacement or amendment/)
      end
      expect(legacy_parent.reload.quarter).to eq(2)
    end

    it "enforces composite tenant foreign keys for supersedes, effective_baseline, and external_original_document" do
      company # persist before savepoints so rollback doesn't clear company.id
      other_company = create(:company)
      other_actor = create(:user, company: other_company, organization: other_company.organization)
      other_filing = described_class.create!(
        company: other_company,
        filing_type: "w1",
        tax_year: 2026,
        quarter: 3,
        status: "accepted",
        submitted_at: 2.days.ago,
        resolved_at: 1.day.ago,
        confirmation_number: "OTHER-1",
        source_fingerprint: "a" * 64,
        lineage_preserved: true
      )
      other_doc = create(:client_document, company: other_company, uploaded_by: other_actor, category: "filing_evidence", visible_to_client: false)

      expect do
        ApplicationRecord.transaction(requires_new: true) do
          described_class.connection.execute(
            ApplicationRecord.sanitize_sql_array([
              "INSERT INTO payroll_filing_records (company_id, filing_type, tax_year, quarter, agency, filing_kind, sequence_number, amendment_track, lineage_preserved, supersedes_filing_record_id, status, submitted_at, confirmation_number, source_fingerprint, source_snapshot, created_at, updated_at) VALUES (?, 'w1', 2026, 3, '', 'amendment', 1, '', true, ?, 'submitted', NOW(), 'X-TENANT', ?, '{}', NOW(), NOW())",
              company.id,
              other_filing.id,
              "c" * 64
            ])
          )
        end
      end.to raise_error(ActiveRecord::InvalidForeignKey, /fk_payroll_filing_records_supersedes_tenant/)

      expect do
        ApplicationRecord.transaction(requires_new: true) do
          described_class.connection.execute(
            ApplicationRecord.sanitize_sql_array([
              "INSERT INTO payroll_filing_records (company_id, filing_type, tax_year, quarter, agency, filing_kind, sequence_number, amendment_track, lineage_preserved, effective_baseline_filing_record_id, status, submitted_at, confirmation_number, source_fingerprint, source_snapshot, created_at, updated_at) VALUES (?, 'w1', 2026, 3, '', 'original', 1, '', true, ?, 'submitted', NOW(), 'X-BASE', ?, '{}', NOW(), NOW())",
              company.id,
              other_filing.id,
              "c" * 64
            ])
          )
        end
      end.to raise_error(ActiveRecord::InvalidForeignKey, /fk_payroll_filing_records_effective_baseline_tenant/)

      expect do
        ApplicationRecord.transaction(requires_new: true) do
          described_class.connection.execute(
            ApplicationRecord.sanitize_sql_array([
              "INSERT INTO payroll_filing_records (company_id, filing_type, tax_year, quarter, agency, filing_kind, sequence_number, amendment_track, lineage_preserved, external_original_reference, external_original_document_id, status, submitted_at, confirmation_number, source_fingerprint, source_snapshot, created_at, updated_at) VALUES (?, 'w1', 2026, 3, '', 'amendment', 1, '', true, '{\"provider_label\":\"Prior Provider\",\"confirmation_number\":\"EXT-1\",\"original_filed_on\":\"2026-07-15\"}', ?, 'submitted', NOW(), 'X-DOC', ?, '{}', NOW(), NOW())",
              company.id,
              other_doc.id,
              "c" * 64
            ])
          )
        end
      end.to raise_error(ActiveRecord::InvalidForeignKey, /fk_payroll_filing_records_external_original_doc_tenant/)
    end

    it "allows replacement originals after rejection and dual adjustment/claim 941 amendments while blocking forks and duplicate in-flight amendments" do
      attempt1 = quarterly_filing(filing_type: "federal_941", lineage_preserved: true, status: "rejected", resolved_at: 2.hours.ago)
      attempt1.save!
      attempt1.update!(superseded_at: 1.hour.ago)

      attempt2 = quarterly_filing(
        filing_type: "federal_941",
        sequence_number: 2,
        lineage_preserved: true,
        supersedes_filing_record: attempt1,
        status: "accepted",
        resolved_at: 30.minutes.ago,
        confirmation_number: "941-ATTEMPT-2"
      )
      attempt2.save!

      # Forking another non-rejected successor off attempt1 is forbidden by non-forking validation and DB index
      forked = quarterly_filing(
        filing_type: "federal_941",
        sequence_number: 3,
        lineage_preserved: true,
        supersedes_filing_record: attempt1,
        status: "submitted",
        confirmation_number: "941-FORK"
      )
      expect(forked).not_to be_valid
      expect(forked.errors[:supersedes_filing_record_id]).to include("already has an active successor filing")

      # Direct SQL savepoint test hitting idx_payroll_filings_non_forking_parent without active-original conflict
      expect do
        ApplicationRecord.transaction(requires_new: true) do
          described_class.connection.execute(
            ApplicationRecord.sanitize_sql_array([
              "INSERT INTO payroll_filing_records (company_id, filing_type, tax_year, quarter, agency, filing_kind, sequence_number, amendment_track, lineage_preserved, superseded_at, supersedes_filing_record_id, status, submitted_at, confirmation_number, source_fingerprint, source_snapshot, created_at, updated_at) VALUES (?, 'federal_941', 2026, 3, '', 'original', 3, '', true, NOW(), ?, 'accepted', NOW(), '941-FORK-SQL', ?, '{}', NOW(), NOW())",
              company.id,
              attempt1.id,
              "b" * 64
            ])
          )
        end
      end.to raise_error(ActiveRecord::RecordNotUnique, /idx_payroll_filings_non_forking_parent/)

      # Dual tracks on federal_941 amendments (adjustment + claim) are allowed simultaneously
      adj = quarterly_filing(
        filing_type: "federal_941",
        filing_kind: "amendment",
        amendment_track: "adjustment",
        sequence_number: 1,
        lineage_preserved: true,
        supersedes_filing_record: attempt2,
        effective_baseline_filing_record: attempt2,
        status: "submitted",
        confirmation_number: "941X-ADJ-1"
      )
      claim = quarterly_filing(
        filing_type: "federal_941",
        filing_kind: "amendment",
        amendment_track: "claim",
        sequence_number: 1,
        lineage_preserved: true,
        supersedes_filing_record: attempt2,
        effective_baseline_filing_record: attempt2,
        status: "submitted",
        confirmation_number: "941X-CLM-1"
      )
      adj.save!
      claim.save!

      # Second in-flight adjustment amendment on same period/track is forbidden
      dup_inflight = quarterly_filing(
        filing_type: "federal_941",
        filing_kind: "amendment",
        amendment_track: "adjustment",
        sequence_number: 2,
        lineage_preserved: true,
        supersedes_filing_record: adj,
        status: "submitted",
        confirmation_number: "941X-ADJ-2"
      )
      expect(dup_inflight).not_to be_valid
    end

    it "rejects forbidden document ID keys inside external_original_reference and enforces amendment track/sequence ordering at model and DB layers" do
      original = quarterly_filing(filing_type: "federal_941", lineage_preserved: true, status: "accepted", resolved_at: 2.hours.ago)
      original.save!

      %w[document_id client_document_id external_original_document_id custom_document_id].each do |bad_key|
        bad_ext = quarterly_filing(
          filing_type: "w1",
          quarter: 4,
          filing_kind: "amendment",
          sequence_number: 1,
          lineage_preserved: true,
          external_original_reference: { "provider_label" => "PriorPay", bad_key => 42 },
          confirmation_number: "BAD-EXT-#{bad_key}"
        )
        expect(bad_ext).not_to be_valid
        expect(bad_ext.errors[:external_original_reference]).to include("cannot contain document ID keys; use external_original_document_id instead")
      end

      adj1 = quarterly_filing(
        filing_type: "federal_941",
        filing_kind: "amendment",
        amendment_track: "adjustment",
        sequence_number: 1,
        lineage_preserved: true,
        supersedes_filing_record: original,
        effective_baseline_filing_record: original,
        status: "accepted",
        resolved_at: 1.hour.ago,
        confirmation_number: "941X-ADJ-1"
      )
      adj1.save!

      # Cross-track parent amendment is rejected at both model and DB trigger layers
      cross_track = quarterly_filing(
        filing_type: "federal_941",
        filing_kind: "amendment",
        amendment_track: "claim",
        sequence_number: 2,
        lineage_preserved: true,
        supersedes_filing_record: adj1,
        confirmation_number: "941X-CROSS-TRACK"
      )
      expect(cross_track).not_to be_valid
      expect(cross_track.errors[:supersedes_filing_record]).to include("must be an earlier filing record for the same filing period, type, and track")

      expect do
        ApplicationRecord.transaction(requires_new: true) do
          described_class.connection.execute(
            ApplicationRecord.sanitize_sql_array([
              "INSERT INTO payroll_filing_records (company_id, filing_type, tax_year, quarter, agency, filing_kind, sequence_number, amendment_track, lineage_preserved, supersedes_filing_record_id, status, submitted_at, confirmation_number, source_fingerprint, source_snapshot, created_at, updated_at) VALUES (?, 'federal_941', 2026, 3, '', 'amendment', 2, 'claim', true, ?, 'submitted', NOW(), '941X-SQL-CROSS', ?, '{}', NOW(), NOW())",
              company.id,
              adj1.id,
              "d" * 64
            ])
          )
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /Amendment must supersede a filing record for the same filing period and type/)

      # Superseded original cannot be amended at model layer
      superseded_orig = quarterly_filing(quarter: 1, lineage_preserved: true, status: "rejected", resolved_at: 2.hours.ago)
      superseded_orig.save!
      superseded_orig.update!(superseded_at: 1.hour.ago)
      quarterly_filing(
        quarter: 1,
        sequence_number: 2,
        lineage_preserved: true,
        supersedes_filing_record: superseded_orig,
        status: "accepted",
        resolved_at: 30.minutes.ago,
        confirmation_number: "W1-Q1-REPL"
      ).save!

      amend_superseded = quarterly_filing(
        quarter: 1,
        filing_kind: "amendment",
        sequence_number: 1,
        lineage_preserved: true,
        supersedes_filing_record: superseded_orig,
        confirmation_number: "W1-Q1-BAD-AMEND"
      )
      expect(amend_superseded).not_to be_valid
      expect(amend_superseded.errors[:supersedes_filing_record]).to include("cannot supersede a superseded original filing")
    end

    it "blocks stale forks, invalid original predecessors, mismatched baselines, 2026 legacy splits, non-scalar external references, and blocked/archived event documents at the DB trigger layer" do
      # 1. Stale fork D (supersedes = A, seq = 3) after Accepted A -> Rejected B -> Accepted C is rejected by DB trigger
      orig_a = quarterly_filing(quarter: 2, lineage_preserved: true, status: "accepted", resolved_at: 4.hours.ago, confirmation_number: "W1-A")
      orig_a.save!

      amend_b = quarterly_filing(
        quarter: 2,
        filing_kind: "amendment",
        sequence_number: 1,
        lineage_preserved: true,
        supersedes_filing_record: orig_a,
        effective_baseline_filing_record: orig_a,
        status: "rejected",
        resolved_at: 3.hours.ago,
        confirmation_number: "W1-B-REJ"
      )
      amend_b.save!

      amend_c = quarterly_filing(
        quarter: 2,
        filing_kind: "amendment",
        sequence_number: 2,
        lineage_preserved: true,
        supersedes_filing_record: amend_b,
        effective_baseline_filing_record: orig_a,
        status: "accepted",
        resolved_at: 2.hours.ago,
        confirmation_number: "W1-C-ACC"
      )
      amend_c.save!

      # Direct SQL stale fork D pointing back to A (or B) with sequence 3 is blocked by DB trigger
      [ orig_a.id, amend_b.id ].each do |stale_parent_id|
        expect do
          ApplicationRecord.transaction(requires_new: true) do
            described_class.connection.execute(
              ApplicationRecord.sanitize_sql_array([
                "INSERT INTO payroll_filing_records (company_id, filing_type, tax_year, quarter, agency, filing_kind, sequence_number, amendment_track, lineage_preserved, supersedes_filing_record_id, effective_baseline_filing_record_id, status, submitted_at, confirmation_number, source_fingerprint, source_snapshot, created_at, updated_at) VALUES (?, 'w1', 2026, 2, '', 'amendment', 3, '', true, ?, ?, 'submitted', NOW(), 'W1-D-FORK', ?, '{}', NOW(), NOW())",
                company.id,
                stale_parent_id,
                amend_c.id,
                "d" * 64
              ])
            )
          end
        end.to raise_error(ActiveRecord::StatementInvalid, /Amendment must supersede the latest amendment in the chain/)
      end

      # Mismatched effective_baseline_filing_record_id on D (pointing to A instead of accepted C) is blocked by DB trigger
      expect do
        ApplicationRecord.transaction(requires_new: true) do
          described_class.connection.execute(
            ApplicationRecord.sanitize_sql_array([
              "INSERT INTO payroll_filing_records (company_id, filing_type, tax_year, quarter, agency, filing_kind, sequence_number, amendment_track, lineage_preserved, supersedes_filing_record_id, effective_baseline_filing_record_id, status, submitted_at, confirmation_number, source_fingerprint, source_snapshot, created_at, updated_at) VALUES (?, 'w1', 2026, 2, '', 'amendment', 3, '', true, ?, ?, 'submitted', NOW(), 'W1-D-BAD-BASE', ?, '{}', NOW(), NOW())",
              company.id,
              amend_c.id,
              orig_a.id,
              "d" * 64
            ])
          )
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /Amendment effective baseline must reference the latest accepted amendment/)

      # 2. First amendment pointing at submitted, rejected, or superseded original is blocked by DB trigger
      submitted_orig = quarterly_filing(quarter: 1, lineage_preserved: true, status: "submitted", confirmation_number: "W1-Q1-SUB")
      submitted_orig.save!
      rejected_orig = quarterly_filing(quarter: 3, lineage_preserved: true, status: "rejected", resolved_at: 2.hours.ago, confirmation_number: "W1-Q3-REJ")
      rejected_orig.save!
      superseded_orig = quarterly_filing(quarter: 4, lineage_preserved: true, status: "accepted_with_errors", resolved_at: 3.hours.ago, confirmation_number: "W1-Q4-SUP")
      superseded_orig.save!
      superseded_orig.update!(superseded_at: 2.hours.ago)
      quarterly_filing(quarter: 4, sequence_number: 2, lineage_preserved: true, supersedes_filing_record: superseded_orig, status: "accepted", resolved_at: 1.hour.ago, confirmation_number: "W1-Q4-REPL").save!

      [
        [ 1, submitted_orig.id ],
        [ 3, rejected_orig.id ],
        [ 4, superseded_orig.id ]
      ].each do |q, invalid_parent_id|
        expect do
          ApplicationRecord.transaction(requires_new: true) do
            described_class.connection.execute(
              ApplicationRecord.sanitize_sql_array([
                "INSERT INTO payroll_filing_records (company_id, filing_type, tax_year, quarter, agency, filing_kind, sequence_number, amendment_track, lineage_preserved, supersedes_filing_record_id, effective_baseline_filing_record_id, status, submitted_at, confirmation_number, source_fingerprint, source_snapshot, created_at, updated_at) VALUES (?, 'w1', 2026, ?, '', 'amendment', 1, '', true, ?, ?, 'submitted', NOW(), 'W1-BAD-ORIG', ?, '{}', NOW(), NOW())",
                company.id,
                q,
                invalid_parent_id,
                invalid_parent_id,
                "e" * 64
              ])
            )
          end
        end.to raise_error(ActiveRecord::StatementInvalid, /First amendment must supersede an active accepted original filing/)
      end

      # 3. 2026 legacy W-2 original CANNOT be superseded by an ssa or drt amendment (model + DB trigger)
      legacy_2026 = filing(agency: "legacy", tax_year: 2026, lineage_preserved: true, status: "accepted", resolved_at: 1.hour.ago)
      legacy_2026.save!

      %w[ssa drt].each do |target_agency|
        bad_split = filing(
          agency: target_agency,
          tax_year: 2026,
          filing_kind: "amendment",
          sequence_number: 1,
          lineage_preserved: true,
          supersedes_filing_record: legacy_2026,
          effective_baseline_filing_record: legacy_2026,
          confirmation_number: "W2-2026-BAD-SPLIT"
        )
        expect(bad_split).not_to be_valid

        expect do
          ApplicationRecord.transaction(requires_new: true) do
            described_class.connection.execute(
              ApplicationRecord.sanitize_sql_array([
                "INSERT INTO payroll_filing_records (company_id, filing_type, tax_year, quarter, agency, filing_kind, sequence_number, amendment_track, lineage_preserved, supersedes_filing_record_id, effective_baseline_filing_record_id, status, submitted_at, confirmation_number, source_fingerprint, source_snapshot, created_at, updated_at) VALUES (?, 'w2_gu_w3_ss', 2026, NULL, ?, 'amendment', 1, '', true, ?, ?, 'submitted', NOW(), 'W2-2026-SQL-SPLIT', ?, '{}', NOW(), NOW())",
                company.id,
                target_agency,
                legacy_2026.id,
                legacy_2026.id,
                "f" * 64
              ])
            )
          end
        end.to raise_error(ActiveRecord::StatementInvalid, /Amendment must supersede a filing record for the same filing period and type/)
      end

      # 4. Strict scalar-only external_original_reference validation (model + DB trigger)
      nested_hash_ext = quarterly_filing(
        filing_type: "swica",
        quarter: 1,
        filing_kind: "amendment",
        sequence_number: 1,
        lineage_preserved: true,
        external_original_reference: {
          "provider_label" => { "document_id" => 7 },
          "confirmation_number" => "EXT-1",
          "original_filed_on" => "2026-04-10"
        },
        confirmation_number: "SWICA-NESTED"
      )
      expect(nested_hash_ext).not_to be_valid
      expect(nested_hash_ext.errors[:external_original_reference]).to include("External original provider label must be a string")

      guam_today = Time.current.in_time_zone("Pacific/Guam").to_date
      future_date_ext = quarterly_filing(
        filing_type: "swica",
        quarter: 1,
        filing_kind: "amendment",
        sequence_number: 1,
        lineage_preserved: true,
        external_original_reference: {
          "provider_label" => "PriorPay",
          "confirmation_number" => "EXT-FUTURE",
          "original_filed_on" => (guam_today + 1.day).iso8601
        },
        confirmation_number: "SWICA-FUTURE"
      )
      expect(future_date_ext).not_to be_valid
      expect(future_date_ext.errors[:external_original_reference]).to include("External original filed date cannot be in the future")

      string_bool_ext = quarterly_filing(
        filing_type: "swica",
        quarter: 1,
        filing_kind: "amendment",
        sequence_number: 1,
        lineage_preserved: true,
        external_original_reference: {
          "provider_label" => "PriorPay",
          "confirmation_number" => "EXT-BOOL",
          "original_filed_on" => "2026-04-10",
          "efile_required_for_original" => "true"
        },
        confirmation_number: "SWICA-STR-BOOL"
      )
      expect(string_bool_ext).not_to be_valid

      expect do
        ApplicationRecord.transaction(requires_new: true) do
          described_class.connection.execute(
            ApplicationRecord.sanitize_sql_array([
              "INSERT INTO payroll_filing_records (company_id, filing_type, tax_year, quarter, agency, filing_kind, sequence_number, amendment_track, lineage_preserved, external_original_reference, status, submitted_at, confirmation_number, source_fingerprint, source_snapshot, created_at, updated_at) VALUES (?, 'swica', 2026, 1, '', 'amendment', 1, '', true, '{\"provider_label\":{\"document_id\":7},\"confirmation_number\":\"EXT-1\",\"original_filed_on\":\"2026-04-10\"}', 'submitted', NOW(), 'SWICA-SQL-NESTED', ?, '{}', NOW(), NOW())",
              company.id,
              "a" * 64
            ])
          )
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /provider_label must be a non-blank string/)

      # Direct SQL empty JSON object {}, missing required keys, and whitespace/vertical-tab-only strings MUST be rejected
      [
        [ "{}", /provider_label must be a non-blank string/ ],
        [ { provider_label: "PriorPay" }.to_json, /confirmation_number must be a non-blank string/ ],
        [ { provider_label: "PriorPay", confirmation_number: "EXT-NO-DATE" }.to_json, /original_filed_on must be a valid YYYY-MM-DD date string/ ],
        [ { provider_label: "\t\n", confirmation_number: "EXT-1", original_filed_on: "2026-04-10" }.to_json, /provider_label must be a non-blank string/ ],
        [ { provider_label: "PriorPay", confirmation_number: "\t", original_filed_on: "2026-04-10" }.to_json, /confirmation_number must be a non-blank string/ ],
        [ { provider_label: "\x0B", confirmation_number: "EXT-1", original_filed_on: "2026-04-10" }.to_json, /provider_label must be a non-blank string/ ],
        [ { provider_label: "PriorPay", confirmation_number: "\x0B", original_filed_on: "2026-04-10" }.to_json, /confirmation_number must be a non-blank string/ ]
      ].each do |bad_json, expected_error|
        expect do
          ApplicationRecord.transaction(requires_new: true) do
            described_class.connection.execute(
              ApplicationRecord.sanitize_sql_array([
                "INSERT INTO payroll_filing_records (company_id, filing_type, tax_year, quarter, agency, filing_kind, sequence_number, amendment_track, lineage_preserved, external_original_reference, status, submitted_at, confirmation_number, source_fingerprint, source_snapshot, created_at, updated_at) VALUES (?, 'swica', 2026, 1, '', 'amendment', 1, '', true, ?, 'submitted', NOW(), 'SWICA-SQL-MISSING', ?, '{}', NOW(), NOW())",
                company.id,
                bad_json,
                "a" * 64
              ])
            )
          end
        end.to raise_error(ActiveRecord::StatementInvalid, expected_error)
      end

      # Direct SQL literal "v" for provider_label and confirmation_number is accepted (PostgreSQL btrim uses \x0B, not \v)
      ApplicationRecord.transaction(requires_new: true) do
        inserted = described_class.connection.select_rows(
          ApplicationRecord.sanitize_sql_array([
            "INSERT INTO payroll_filing_records (company_id, filing_type, tax_year, quarter, agency, filing_kind, sequence_number, amendment_track, lineage_preserved, external_original_reference, status, submitted_at, confirmation_number, source_fingerprint, source_snapshot, created_at, updated_at) VALUES (?, 'swica', 2026, 1, '', 'amendment', 1, '', true, ?, 'submitted', NOW(), 'SWICA-SQL-V', ?, '{}', NOW(), NOW()) RETURNING id",
            company.id,
            { provider_label: "v", confirmation_number: "v", original_filed_on: "2026-04-10" }.to_json,
            "a" * 64
          ])
        )
        expect(inserted.length).to eq(1)
        raise ActiveRecord::Rollback
      end

      # The trigger compares against PostgreSQL's Guam date, so the SQL
      # boundary cases read the same clock instead of Ruby's.
      pg_guam_today = Date.iso8601(
        described_class.connection.select_value("SELECT (CURRENT_TIMESTAMP AT TIME ZONE 'Pacific/Guam')::date").to_s
      )

      # Direct SQL tomorrow in Pacific/Guam (ChST) MUST be rejected strictly (no +1 day grace)
      guam_tomorrow = (pg_guam_today + 1.day).iso8601
      expect do
        ApplicationRecord.transaction(requires_new: true) do
          described_class.connection.execute(
            ApplicationRecord.sanitize_sql_array([
              "INSERT INTO payroll_filing_records (company_id, filing_type, tax_year, quarter, agency, filing_kind, sequence_number, amendment_track, lineage_preserved, external_original_reference, status, submitted_at, confirmation_number, source_fingerprint, source_snapshot, created_at, updated_at) VALUES (?, 'swica', 2026, 1, '', 'amendment', 1, '', true, ?, 'submitted', NOW(), 'SWICA-SQL-FUTURE', ?, '{}', NOW(), NOW())",
              company.id,
              { provider_label: "PriorPay", confirmation_number: "EXT-FUT", original_filed_on: guam_tomorrow }.to_json,
              "a" * 64
            ])
          )
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /original_filed_on cannot be in the future/)

      # Direct SQL today in Pacific/Guam (ChST) is accepted
      ApplicationRecord.transaction(requires_new: true) do
        inserted = described_class.connection.select_rows(
          ApplicationRecord.sanitize_sql_array([
            "INSERT INTO payroll_filing_records (company_id, filing_type, tax_year, quarter, agency, filing_kind, sequence_number, amendment_track, lineage_preserved, external_original_reference, status, submitted_at, confirmation_number, source_fingerprint, source_snapshot, created_at, updated_at) VALUES (?, 'swica', 2026, 1, '', 'amendment', 1, '', true, ?, 'submitted', NOW(), 'SWICA-SQL-TODAY', ?, '{}', NOW(), NOW()) RETURNING id",
            company.id,
            { provider_label: "PriorPay", confirmation_number: "EXT-TODAY", original_filed_on: pg_guam_today.iso8601 }.to_json,
            "a" * 64
          ])
        )
        expect(inserted.length).to eq(1)
        raise ActiveRecord::Rollback
      end

      # 4b. First amendment in a chain (both parentless external-original root AND in-app original amendment) MUST use sequence_number = 1
      expect do
        ApplicationRecord.transaction(requires_new: true) do
          described_class.connection.execute(
            ApplicationRecord.sanitize_sql_array([
              "INSERT INTO payroll_filing_records (company_id, filing_type, tax_year, quarter, agency, filing_kind, sequence_number, amendment_track, lineage_preserved, external_original_reference, status, submitted_at, confirmation_number, source_fingerprint, source_snapshot, created_at, updated_at) VALUES (?, 'swica', 2026, 1, '', 'amendment', 2, '', true, ?, 'submitted', NOW(), 'SWICA-EXT-SEQ2', ?, '{}', NOW(), NOW())",
              company.id,
              { provider_label: "PriorPay", confirmation_number: "EXT-SEQ2", original_filed_on: "2026-04-10" }.to_json,
              "a" * 64
            ])
          )
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /First amendment in a chain must use sequence_number 1/)

      swica_q4_orig = quarterly_filing(filing_type: "swica", quarter: 4, lineage_preserved: true, status: "accepted", resolved_at: 2.hours.ago, confirmation_number: "SWICA-Q4-ORIG")
      swica_q4_orig.save!

      bad_in_app_seq2 = quarterly_filing(
        filing_type: "swica",
        quarter: 4,
        filing_kind: "amendment",
        sequence_number: 2,
        lineage_preserved: true,
        supersedes_filing_record: swica_q4_orig,
        effective_baseline_filing_record: swica_q4_orig,
        confirmation_number: "SWICA-Q4-INAPP-SEQ2"
      )
      expect(bad_in_app_seq2).not_to be_valid
      expect(bad_in_app_seq2.errors[:sequence_number]).to include("must be 1 for the first amendment in a chain")

      expect do
        ApplicationRecord.transaction(requires_new: true) do
          described_class.connection.execute(
            ApplicationRecord.sanitize_sql_array([
              "INSERT INTO payroll_filing_records (company_id, filing_type, tax_year, quarter, agency, filing_kind, sequence_number, amendment_track, lineage_preserved, supersedes_filing_record_id, effective_baseline_filing_record_id, status, submitted_at, confirmation_number, source_fingerprint, source_snapshot, created_at, updated_at) VALUES (?, 'swica', 2026, 4, '', 'amendment', 2, '', true, ?, ?, 'submitted', NOW(), 'SWICA-Q4-SQL-SEQ2', ?, '{}', NOW(), NOW())",
              company.id,
              swica_q4_orig.id,
              swica_q4_orig.id,
              "a" * 64
            ])
          )
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /First amendment in a chain must use sequence_number 1/)

      # 4c. Direct SQL retry after rejected amendment CANNOT change correction_group_id, and append after accepted
      # external-original amendment CANNOT drop or alter external_original_reference
      ext_ref_json = { provider_label: "PriorPay", confirmation_number: "EXT-CHAIN-1", original_filed_on: "2026-04-10" }
      ext_rejected = quarterly_filing(
        filing_type: "swica",
        quarter: 3,
        filing_kind: "amendment",
        sequence_number: 1,
        lineage_preserved: true,
        correction_group_id: "grp-keep-1",
        external_original_reference: ext_ref_json,
        status: "rejected",
        resolved_at: 2.hours.ago,
        confirmation_number: "SWICA-EXT-REJ-1"
      )
      ext_rejected.save!

      expect do
        ApplicationRecord.transaction(requires_new: true) do
          described_class.connection.execute(
            ApplicationRecord.sanitize_sql_array([
              "INSERT INTO payroll_filing_records (company_id, filing_type, tax_year, quarter, agency, filing_kind, sequence_number, amendment_track, lineage_preserved, supersedes_filing_record_id, effective_baseline_filing_record_id, correction_group_id, external_original_reference, status, submitted_at, confirmation_number, source_fingerprint, source_snapshot, created_at, updated_at) VALUES (?, 'swica', 2026, 3, '', 'amendment', 2, '', true, ?, NULL, 'grp-tampered', ?, 'submitted', NOW(), 'SWICA-EXT-BAD-GRP', ?, '{}', NOW(), NOW())",
              company.id,
              ext_rejected.id,
              ext_ref_json.to_json,
              "b" * 64
            ])
          )
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /Retried amendment must preserve correction_group_id unchanged/)

      ext_accepted = quarterly_filing(
        filing_type: "swica",
        quarter: 3,
        filing_kind: "amendment",
        sequence_number: 2,
        lineage_preserved: true,
        supersedes_filing_record: ext_rejected,
        effective_baseline_filing_record: nil,
        correction_group_id: "grp-keep-1",
        external_original_reference: ext_ref_json,
        status: "accepted",
        resolved_at: 1.hour.ago,
        confirmation_number: "SWICA-EXT-ACC-2"
      )
      ext_accepted.save!

      [
        nil,
        { provider_label: "Different Provider", confirmation_number: "EXT-CHAIN-2", original_filed_on: "2026-04-10" }.to_json
      ].each do |tampered_ext_ref|
        expect do
          ApplicationRecord.transaction(requires_new: true) do
            described_class.connection.execute(
              ApplicationRecord.sanitize_sql_array([
                "INSERT INTO payroll_filing_records (company_id, filing_type, tax_year, quarter, agency, filing_kind, sequence_number, amendment_track, lineage_preserved, supersedes_filing_record_id, effective_baseline_filing_record_id, external_original_reference, status, submitted_at, confirmation_number, source_fingerprint, source_snapshot, created_at, updated_at) VALUES (?, 'swica', 2026, 3, '', 'amendment', 3, '', true, ?, ?, ?, 'submitted', NOW(), 'SWICA-EXT-BAD-REF', ?, '{}', NOW(), NOW())",
                company.id,
                ext_accepted.id,
                ext_accepted.id,
                tampered_ext_ref,
                "c" * 64
              ])
            )
          end
        end.to raise_error(ActiveRecord::StatementInvalid, /Amendment in an external-original chain must preserve external_original_reference unchanged/)
      end

      # 5. Direct SQL INSERT into payroll_filing_events and external_original_document_id rejects archived & scan-blocked docs
      actor = create(:user, company: company, organization: company.organization, role: "admin")
      archived_doc = create(:client_document, company: company, uploaded_by: actor, category: "filing_evidence", visible_to_client: false, archived_at: 1.hour.ago, archived_by: actor)
      blocked_docs = ClientDocumentScanner::BLOCKED_STATUSES.map do |blocked_status|
        create(:client_document, company: company, uploaded_by: actor, category: "filing_evidence", visible_to_client: false, scan_status: blocked_status)
      end

      expect do
        ApplicationRecord.transaction(requires_new: true) do
          described_class.connection.execute(
            ApplicationRecord.sanitize_sql_array([
              "INSERT INTO payroll_filing_events (payroll_filing_record_id, company_id, recorded_by_id, evidence_document_id, event_type, to_status, occurred_at, reference_number, preparer_name, source_fingerprint, source_snapshot, idempotency_key, created_at, updated_at) VALUES (?, ?, ?, ?, 'accepted', 'accepted', NOW(), 'REF-ARCH', 'Dana', ?, '{}', ?, NOW(), NOW())",
              orig_a.id,
              company.id,
              actor.id,
              archived_doc.id,
              "a" * 64,
              SecureRandom.uuid
            ])
          )
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /Filing evidence document must be active and unarchived/)

      blocked_docs.each do |blocked_doc|
        expect do
          ApplicationRecord.transaction(requires_new: true) do
            described_class.connection.execute(
              ApplicationRecord.sanitize_sql_array([
                "INSERT INTO payroll_filing_events (payroll_filing_record_id, company_id, recorded_by_id, evidence_document_id, event_type, to_status, occurred_at, reference_number, preparer_name, source_fingerprint, source_snapshot, idempotency_key, created_at, updated_at) VALUES (?, ?, ?, ?, 'accepted', 'accepted', NOW(), 'REF-BLK', 'Dana', ?, '{}', ?, NOW(), NOW())",
                orig_a.id,
                company.id,
                actor.id,
                blocked_doc.id,
                "a" * 64,
                SecureRandom.uuid
              ])
            )
          end
        end.to raise_error(ActiveRecord::StatementInvalid, /Filing evidence document is blocked by safety scan status/)

        expect do
          ApplicationRecord.transaction(requires_new: true) do
            described_class.connection.execute(
              ApplicationRecord.sanitize_sql_array([
                "INSERT INTO payroll_filing_records (company_id, filing_type, tax_year, quarter, agency, filing_kind, sequence_number, amendment_track, lineage_preserved, external_original_reference, external_original_document_id, status, submitted_at, confirmation_number, source_fingerprint, source_snapshot, created_at, updated_at) VALUES (?, 'swica', 2026, 2, '', 'amendment', 1, '', true, '{\"provider_label\":\"PriorPay\",\"confirmation_number\":\"EXT-1\",\"original_filed_on\":\"2026-04-10\"}', ?, 'submitted', NOW(), 'SWICA-BLK-DOC', ?, '{}', NOW(), NOW())",
                company.id,
                blocked_doc.id,
                "a" * 64
              ])
            )
          end
        end.to raise_error(ActiveRecord::StatementInvalid, /External original evidence document is blocked by safety scan status/)
      end
    end
    it "rejects a direct SQL external-original root amendment beside an in-app original, including a pre-2026 legacy W-2 original" do
      ext_ref = { provider_label: "PriorPay", confirmation_number: "EXT-BESIDE", original_filed_on: "2026-04-10" }.to_json
      insert_external_root = lambda do |filing_type:, tax_year:, quarter:, agency:, confirmation:|
        ApplicationRecord.transaction(requires_new: true) do
          described_class.connection.select_rows(
            ApplicationRecord.sanitize_sql_array([
              "INSERT INTO payroll_filing_records (company_id, filing_type, tax_year, quarter, agency, filing_kind, sequence_number, amendment_track, lineage_preserved, external_original_reference, status, submitted_at, confirmation_number, source_fingerprint, source_snapshot, created_at, updated_at) VALUES (?, ?, ?, ?, ?, 'amendment', 1, '', true, ?, 'submitted', NOW(), ?, ?, '{}', NOW(), NOW()) RETURNING id",
              company.id,
              filing_type,
              tax_year,
              quarter,
              agency,
              ext_ref,
              confirmation,
              "a" * 64
            ])
          )
        end
      end
      beside_original = /External original references are only allowed when no in-app original exists for this filing/

      quarterly_filing(filing_type: "swica", quarter: 2, status: "rejected", resolved_at: 1.hour.ago, confirmation_number: "SWICA-Q2-ORIG").save!
      expect do
        insert_external_root.call(filing_type: "swica", tax_year: 2026, quarter: 2, agency: "", confirmation: "SWICA-Q2-EXT")
      end.to raise_error(ActiveRecord::StatementInvalid, beside_original)

      filing(agency: "legacy", tax_year: 2025, status: "accepted", resolved_at: 1.hour.ago, confirmation_number: "W2-2025-LEGACY").save!
      %w[ssa drt].each do |agency|
        expect do
          insert_external_root.call(filing_type: "w2_gu_w3_ss", tax_year: 2025, quarter: nil, agency: agency, confirmation: "W2-2025-EXT-#{agency}")
        end.to raise_error(ActiveRecord::StatementInvalid, beside_original)
      end

      ApplicationRecord.transaction(requires_new: true) do
        inserted = insert_external_root.call(filing_type: "swica", tax_year: 2026, quarter: 1, agency: "", confirmation: "SWICA-Q1-EXT")
        expect(inserted.length).to eq(1)
        raise ActiveRecord::Rollback
      end
    end
  end

  describe "BEFORE UPDATE immutability trigger on preserved-lineage rows" do
    it "blocks clearing lineage_preserved, mutating submission evidence, invalid status re-opening, and mutating superseded rows via model and direct SQL" do
      record = quarterly_filing(lineage_preserved: true, confirmation_number: "ORIG-CONF-1", submitted_at: 2.hours.ago)
      record.save!

      # Model blocks clearing lineage_preserved
      expect(record.update(lineage_preserved: false)).to be(false)
      record.reload

      # Direct SQL blocks clearing lineage_preserved
      expect do
        ApplicationRecord.transaction(requires_new: true) do
          described_class.where(id: record.id).update_all(lineage_preserved: false)
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /Preserved filing lineage flag cannot be cleared/)

      # Direct SQL blocks overwriting submission evidence
      expect do
        ApplicationRecord.transaction(requires_new: true) do
          described_class.where(id: record.id).update_all(confirmation_number: "OVERWRITTEN")
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /Preserved filing submission evidence is immutable/)

      expect do
        ApplicationRecord.transaction(requires_new: true) do
          described_class.where(id: record.id).update_all(source_fingerprint: "f" * 64)
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /Preserved filing submission evidence is immutable/)

      # Forward-only outcome allowed
      resolved_time = 1.hour.ago.change(usec: 0)
      record.update!(status: "rejected", resolved_at: resolved_time)
      expect(record.reload).to have_attributes(status: "rejected", confirmation_number: "ORIG-CONF-1", resolved_at: resolved_time)

      # Re-opening rejected -> submitted in place is blocked at both model and DB layers
      expect(record.update(status: "submitted")).to be(false)
      record.reload
      expect do
        ApplicationRecord.transaction(requires_new: true) do
          described_class.where(id: record.id).update_all(status: "submitted")
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /Invalid status transition for preserved filing record/)

      expect(described_class::FROZEN_PRESERVED_ATTRIBUTES).to include("id", "created_at")

      # Standalone supersession without a replacement fails deferred constraint check (UPDATE and INSERT)
      expect do
        ApplicationRecord.transaction(requires_new: true) do
          record.update!(superseded_at: 30.minutes.ago)
          described_class.connection.execute("SET CONSTRAINTS payroll_filing_records_supersession_replacement IMMEDIATE")
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /Superseded original filing record requires a replacement original/)
      record.reload
      expect(record.superseded_at).to be_nil

      expect do
        ApplicationRecord.transaction(requires_new: true) do
          described_class.connection.execute(
            ApplicationRecord.sanitize_sql_array([
              "INSERT INTO payroll_filing_records (company_id, filing_type, tax_year, quarter, agency, filing_kind, sequence_number, amendment_track, lineage_preserved, superseded_at, status, submitted_at, confirmation_number, source_fingerprint, source_snapshot, created_at, updated_at) VALUES (?, 'w1', 2026, 4, '', 'original', 1, '', true, NOW(), 'rejected', NOW(), 'ORPHAN-SUP', ?, '{}', NOW(), NOW())",
              company.id,
              "d" * 64
            ])
          )
          described_class.connection.execute("SET CONSTRAINTS payroll_filing_records_supersession_replacement IMMEDIATE")
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /Superseded original filing record requires a replacement original/)

      # Atomic supersession + replacement original passes deferred constraint check cleanly
      record.update!(superseded_at: 30.minutes.ago)
      replacement = quarterly_filing(
        sequence_number: 2,
        lineage_preserved: true,
        supersedes_filing_record: record,
        confirmation_number: "ORIG-CONF-2"
      )
      replacement.save!
      described_class.connection.execute("SET CONSTRAINTS payroll_filing_records_supersession_replacement IMMEDIATE")

      # Deleting the sole leaf replacement original strands the superseded predecessor and fails deferred check at commit
      expect do
        ApplicationRecord.transaction(requires_new: true) do
          described_class.where(id: replacement.id).delete_all
          described_class.connection.execute("SET CONSTRAINTS payroll_filing_records_supersession_replacement_delete IMMEDIATE")
        end
      end.to raise_error(ActiveRecord::StatementInvalid) do |error|
        expect(error.cause).to be_a(PG::CheckViolation)
        expect(error.message).to match(/Cannot delete the sole replacement for a superseded filing record/)
      end
      expect(described_class.exists?(replacement.id)).to be(true)

      # Deleting both leaf replacement and superseded predecessor in the same transaction succeeds (e.g. tenant teardown)
      ApplicationRecord.transaction(requires_new: true) do
        described_class.where(id: replacement.id).delete_all
        described_class.where(id: record.id).delete_all
        described_class.connection.execute("SET CONSTRAINTS payroll_filing_records_supersession_replacement_delete IMMEDIATE")
        raise ActiveRecord::Rollback
      end

      # Once superseded, NO domain column may change
      expect(record.update(status: "accepted")).to be(false)
      record.reload
      expect do
        ApplicationRecord.transaction(requires_new: true) do
          described_class.where(id: record.id).update_all(superseded_at: Time.current)
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /Superseded filing records are immutable/)
    end

    it "blocks correction_needed or supersession once an amendment child references the original" do
      original = quarterly_filing(lineage_preserved: true, status: "accepted", resolved_at: 2.hours.ago)
      original.save!

      # accepted -> needs_correction keeping resolved_at unchanged is allowed when no amendment child exists
      original_without_amendment = quarterly_filing(quarter: 2, lineage_preserved: true, status: "accepted", resolved_at: 2.hours.ago)
      original_without_amendment.save!
      expect do
        ApplicationRecord.transaction(requires_new: true) do
          described_class.where(id: original_without_amendment.id).update_all(status: "needs_correction", resolved_at: nil)
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /Invalid status transition for preserved filing record/)
      original_without_amendment.update!(status: "needs_correction")
      expect(original_without_amendment.reload.status).to eq("needs_correction")

      # Add amendment child against `original`
      described_class.create!(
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
        submitted_at: 1.hour.ago,
        confirmation_number: "W1-AMEND-1",
        source_fingerprint: "d" * 64
      )

      expect(original.update(status: "needs_correction")).to be(false)
      original.reload
      expect do
        ApplicationRecord.transaction(requires_new: true) do
          described_class.where(id: original.id).update_all(status: "needs_correction")
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /Filing record with an amendment cannot transition/)

      # Legacy (lineage_preserved = false) original with an amendment child is also guarded at both model and DB layers
      legacy_original = quarterly_filing(quarter: 1, lineage_preserved: false, status: "accepted", resolved_at: 2.hours.ago)
      legacy_original.save!
      described_class.create!(
        company: company,
        filing_type: "w1",
        tax_year: 2026,
        quarter: 1,
        filing_kind: "amendment",
        sequence_number: 1,
        lineage_preserved: true,
        supersedes_filing_record: legacy_original,
        effective_baseline_filing_record: legacy_original,
        status: "submitted",
        submitted_at: 1.hour.ago,
        confirmation_number: "W1-Q1-AMEND-1",
        source_fingerprint: "e" * 64
      )

      expect(legacy_original.update(status: "needs_correction")).to be(false)
      legacy_original.reload
      expect(legacy_original.update(status: "submitted")).to be(false)
      legacy_original.reload

      %w[needs_correction submitted].each do |blocked_status|
        expect do
          ApplicationRecord.transaction(requires_new: true) do
            described_class.where(id: legacy_original.id).update_all(status: blocked_status)
          end
        end.to raise_error(ActiveRecord::StatementInvalid, /Filing record with an amendment cannot transition/)
      end

      expect do
        ApplicationRecord.transaction(requires_new: true) do
          described_class.where(id: legacy_original.id).update_all(superseded_at: Time.current, lineage_preserved: true)
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /Filing record cannot be superseded once an amendment exists/)
    end
  end

  describe "forced-RLS payroll_app trigger enforcement on preserved-lineage filing records", :rls do
    include EnforcedRlsHelpers

    let(:connection) { ActiveRecord::Base.connection }

    it "enforces preserved-lineage immutability and amendment-child guards under payroll_app (NOBYPASSRLS)" do
      rls_company = create(:company)
      original = nil
      TenantScope.with_company(rls_company.id) do
        original = described_class.create!(
          company: rls_company,
          filing_type: "w1",
          tax_year: 2026,
          quarter: 3,
          status: "submitted",
          submitted_at: 2.hours.ago,
          confirmation_number: "RLS-ORIG-1",
          source_fingerprint: "e" * 64,
          lineage_preserved: true
        )
      end

      enforce_as_runtime_role!
      expect(connection.select_value("SELECT current_user")).to eq("payroll_app")

      TenantScope.with_company(rls_company.id) do
        # Valid forward outcome succeeds under payroll_app
        original.reload.update!(status: "accepted", resolved_at: 1.hour.ago)
        expect(original.reload.status).to eq("accepted")

        # Direct SQL overwrite of confirmation_number blocked under payroll_app
        expect do
          ApplicationRecord.transaction(requires_new: true) do
            connection.execute(
              ApplicationRecord.sanitize_sql_array([
                "UPDATE payroll_filing_records SET confirmation_number = 'TAMPERED' WHERE id = ?",
                original.id
              ])
            )
          end
        end.to raise_error(ActiveRecord::StatementInvalid, /Preserved filing submission evidence is immutable/)

        # Create amendment child under payroll_app and confirm trigger blocks needs_correction
        described_class.create!(
          company: rls_company,
          filing_type: "w1",
          tax_year: 2026,
          quarter: 3,
          filing_kind: "amendment",
          sequence_number: 1,
          lineage_preserved: true,
          supersedes_filing_record: original,
          effective_baseline_filing_record: original,
          status: "submitted",
          submitted_at: 30.minutes.ago,
          confirmation_number: "RLS-AMEND-1",
          source_fingerprint: "f" * 64
        )

        expect do
          ApplicationRecord.transaction(requires_new: true) do
            connection.execute(
              ApplicationRecord.sanitize_sql_array([
                "UPDATE payroll_filing_records SET status = 'needs_correction' WHERE id = ?",
                original.id
              ])
            )
          end
        end.to raise_error(ActiveRecord::StatementInvalid, /Filing record with an amendment cannot transition/)

        # Legacy (lineage_preserved = false) original with an amendment child is also blocked under forced RLS payroll_app
        legacy_original = described_class.create!(
          company: rls_company,
          filing_type: "w1",
          tax_year: 2026,
          quarter: 2,
          status: "accepted",
          submitted_at: 3.hours.ago,
          resolved_at: 2.hours.ago,
          confirmation_number: "RLS-LEGACY-1",
          source_fingerprint: "c" * 64,
          lineage_preserved: false
        )
        described_class.create!(
          company: rls_company,
          filing_type: "w1",
          tax_year: 2026,
          quarter: 2,
          filing_kind: "amendment",
          sequence_number: 1,
          lineage_preserved: true,
          supersedes_filing_record: legacy_original,
          effective_baseline_filing_record: legacy_original,
          status: "submitted",
          submitted_at: 1.hour.ago,
          confirmation_number: "RLS-LEGACY-AMEND-1",
          source_fingerprint: "d" * 64
        )

        expect(legacy_original.update(status: "needs_correction")).to be(false)
        legacy_original.reload
        expect(legacy_original.update(status: "submitted")).to be(false)
        legacy_original.reload

        %w[needs_correction submitted].each do |blocked_status|
          expect do
            ApplicationRecord.transaction(requires_new: true) do
              connection.execute(
                ApplicationRecord.sanitize_sql_array([
                  "UPDATE payroll_filing_records SET status = ? WHERE id = ?",
                  blocked_status,
                  legacy_original.id
                ])
              )
            end
          end.to raise_error(ActiveRecord::StatementInvalid, /Filing record with an amendment cannot transition/)
        end
      end
    end
  end

  describe "#display_name" do
    it "returns accurate labels for originals and amendments without assuming Schedule B" do
      expect(quarterly_filing(filing_type: "federal_941").display_name).to eq("Federal Form 941")
      expect(quarterly_filing(filing_type: "federal_941", filing_kind: "amendment", amendment_track: "adjustment").display_name).to eq("Form 941-X")
      expect(filing(filing_type: "w2_gu_w3_ss", agency: "ssa").display_name).to eq("W-2GU / W-3SS wage submission")
      expect(filing(filing_type: "w2_gu_w3_ss", agency: "ssa", filing_kind: "amendment").display_name).to eq("Form W-2c / W-3c (SSA)")
      expect(filing(filing_type: "w2_gu_w3_ss", agency: "drt", filing_kind: "amendment").display_name).to eq("Form W-2cGU (Guam DRT)")
      expect(quarterly_filing(filing_type: "w1").display_name).to eq("Guam W-1")
      expect(quarterly_filing(filing_type: "swica").display_name).to eq("SWICA / SW-2")
      expect(quarterly_filing(filing_type: "form_500_payment").display_name).to eq("Form 500 deposit")
      expect(filing(filing_type: "form_1099_nec", agency: "drt").display_name).to eq("1099-NEC / 1096 information return")
    end
  end
end
