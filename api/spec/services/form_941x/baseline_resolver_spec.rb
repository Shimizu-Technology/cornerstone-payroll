# frozen_string_literal: true

require "rails_helper"

RSpec.describe Form941x::BaselineResolver do
  let!(:organization) { create(:organization, status: "active") }
  let!(:company) { create(:company, organization: organization) }
  let!(:admin) { create(:user, role: :org_admin, organization: organization, company: company) }
  let(:first_proof) { proof_document }
  let(:replacement_proof) { proof_document }

  def proof_document
    create(:client_document, company: company, uploaded_by: admin, category: "filing_evidence", visible_to_client: false,
      scan_status: "clean", evidence_retained: true)
  end

  # A filed, settled correction whose verified Column 2 snapshot seeds the
  # quarter baseline.
  def settled_seed!(sequence_number:, document:, original:, disposition:, deltas: {}, line: "line_8_ss_wages")
    seed = Form941xCorrection.create!(company: company, tax_year: 2026, quarter: 3, sequence_number: sequence_number,
      process_type: "underreported", amendment_track: "adjustment", status: "filed", irs_disposition: disposition,
      verified_applied_deltas: deltas, irs_disposition_metadata: { "reference" => "Transcript", "note" => "Checked" },
      baseline_verified_at: Time.current, external_original_document_id: document.id,
      external_original_reference: { "original_filed_on" => "2026-10-30", "original_form_variant" => "941" })
    seed.update_columns(line_values: { line => { "previously_reported" => original },
      "baseline" => { "original" => { line => original }, "applied" => {},
                      "source" => seed.original_source_fingerprint } })
    seed
  end

  def draft(sequence_number:, document: nil)
    Form941xCorrection.create!(company: company, tax_year: 2026, quarter: 3, sequence_number: sequence_number,
      process_type: "underreported", amendment_track: "adjustment", status: "draft", irs_disposition: "pending",
      external_original_document_id: document&.id,
      external_original_reference: document && { "original_filed_on" => "2026-10-30", "original_form_variant" => "941" },
      line_values: { "line_8_ss_wages" => { "corrected" => "14000.00" } })
  end

  context "when a $0 denied seed on one return precedes a seed on replacement proof that settled with a delta" do
    let!(:denied) { settled_seed!(sequence_number: 1, document: first_proof, original: "10000.00", disposition: "denied") }
    let!(:applied) do
      settled_seed!(sequence_number: 2, document: replacement_proof, original: "12000.00", disposition: "applied_as_filed",
        deltas: { "line_8_ss_wages" => "1000.00" })
    end

    it "resolves Column 2 from the applied seed for a correction on the replacement proof" do
      baseline = described_class.new(draft(sequence_number: 3, document: replacement_proof)).call

      expect(baseline.original).to eq("line_8_ss_wages" => "12000.00")
      expect(baseline.previously_reported).to eq("line_8_ss_wages" => "13000.00")
    end

    it "resolves Column 2 from the applied seed, and inherits its source, for a correction without its own source" do
      follow_up = draft(sequence_number: 3)
      resolver = described_class.new(follow_up)

      expect(resolver.call.previously_reported).to eq("line_8_ss_wages" => "13000.00")
      expect(resolver.inherited_source).to eq(applied)
    end
  end

  context "when a correction without its own source inherits replacement proof that never covered a line" do
    let!(:denied) do
      settled_seed!(sequence_number: 1, document: first_proof, original: "11000.00", disposition: "denied",
        line: "line_12_medicare_wages_tips")
    end
    let!(:applied) do
      settled_seed!(sequence_number: 2, document: replacement_proof, original: "12000.00", disposition: "applied_as_filed",
        deltas: { "line_8_ss_wages" => "1000.00" })
    end

    it "takes no Column 2 from a $0 denied seed on a different original return" do
      follow_up = draft(sequence_number: 3)
      follow_up.update_columns(line_values: { "line_12_medicare_wages_tips" => { "corrected" => "16000.00", "previously_reported" => "15000.00" } })
      resolver = described_class.new(follow_up)

      expect(resolver.inherited_source).to eq(applied)
      expect(resolver.call.original).to eq("line_8_ss_wages" => "12000.00")
      expect(resolver.call(include_own_entries: true).previously_reported)
        .to eq("line_8_ss_wages" => "13000.00", "line_12_medicare_wages_tips" => "15000.00")
    end
  end

  describe "order-independent delta-reconciled paired group baselines" do
    let(:group_id) { SecureRandom.uuid }

    def create_paired_seed!(sequence_number:, process_type:, line:, original:, disposition:, deltas:, status: "filed")
      seed = Form941xCorrection.create!(
        company: company,
        tax_year: 2026,
        quarter: 3,
        sequence_number: sequence_number,
        process_type: process_type,
        amendment_track: Form941xCorrection.track_for(process_type),
        correction_group_id: group_id,
        status: status,
        irs_disposition: disposition,
        verified_applied_deltas: disposition == "pending" ? nil : deltas,
        irs_disposition_metadata: disposition == "pending" ? {} : { "reference" => "Transcript", "note" => "Verified" },
        baseline_verified_at: Time.current,
        external_original_document_id: first_proof.id,
        external_original_reference: { "original_filed_on" => "2026-10-30", "original_form_variant" => "941" }
      )
      seed.update_columns(
        line_values: {
          line => { "previously_reported" => original },
          "baseline" => {
            "original" => { line => original },
            "applied" => {},
            "source" => seed.original_source_fingerprint
          }
        }
      )
      seed
    end

    it "reconciles paired Adjustment +$10,000 and Claim -$5,000 on Line 8 to $105,000.00 regardless of settlement order" do
      adj = create_paired_seed!(
        sequence_number: 1,
        process_type: "underreported",
        line: "line_8_ss_wages",
        original: "100000.00",
        disposition: "applied_as_filed",
        deltas: { "line_8_ss_wages" => "10000.00" }
      )
      claim = create_paired_seed!(
        sequence_number: 2,
        process_type: "overreported_claim",
        line: "line_8_ss_wages",
        original: "100000.00",
        disposition: "applied_as_filed",
        deltas: { "line_8_ss_wages" => "-5000.00" }
      )
      adj.update_columns(paired_941x_correction_id: claim.id)
      claim.update_columns(paired_941x_correction_id: adj.id)

      # Order 1: Adjustment settled first, Claim settled second
      adj.update_columns(irs_disposition_recorded_at: Time.utc(2026, 12, 1))
      claim.update_columns(irs_disposition_recorded_at: Time.utc(2026, 12, 5))
      follow_up = Form941xCorrection.new(company: company, tax_year: 2026, quarter: 3)
      order_1 = described_class.new(follow_up).call
      expect(order_1.previously_reported).to eq("line_8_ss_wages" => "105000.00")

      # Order 2: Claim settled first, Adjustment settled second (and reversed applied hash order)
      claim.update_columns(irs_disposition_recorded_at: Time.utc(2026, 12, 1))
      adj.update_columns(irs_disposition_recorded_at: Time.utc(2026, 12, 5))
      order_2 = described_class.new(follow_up).call
      expect(order_2.previously_reported).to eq("line_8_ss_wages" => "105000.00")

      reversed_applied = order_2.applied.to_a.reverse.to_h
      expect(
        described_class::Baseline.new(original: order_2.original, applied: reversed_applied).previously_reported
      ).to eq("line_8_ss_wages" => "105000.00")
    end

    it "reconciles partially_allowed (+$6,000) + denied ($0) to $106,000.00 and preserves original on withdrawn/abandoned" do
      create_paired_seed!(
        sequence_number: 1,
        process_type: "underreported",
        line: "line_8_ss_wages",
        original: "100000.00",
        disposition: "partially_allowed",
        deltas: { "line_8_ss_wages" => "6000.00" }
      )
      create_paired_seed!(
        sequence_number: 2,
        process_type: "overreported_claim",
        line: "line_8_ss_wages",
        original: "100000.00",
        disposition: "denied",
        deltas: {}
      )
      follow_up = Form941xCorrection.new(company: company, tax_year: 2026, quarter: 3)
      expect(described_class.new(follow_up).call.previously_reported).to eq("line_8_ss_wages" => "106000.00")

      # Withdrawn / abandoned contribute $0
      Form941xCorrection.where(company: company, tax_year: 2026, quarter: 3).update_all(
        irs_disposition: "withdrawn_or_resolved",
        verified_applied_deltas: {}
      )
      expect(described_class.new(follow_up).call.previously_reported).to eq("line_8_ss_wages" => "100000.00")
    end

    it "does not mark a paired sibling stale when partner settles ONLY disjoint lines" do
      adj = create_paired_seed!(
        sequence_number: 1,
        process_type: "underreported",
        line: "line_8_ss_wages",
        original: "100000.00",
        disposition: "applied_as_filed",
        deltas: { "line_8_ss_wages" => "10000.00" }
      )
      claim = create_paired_seed!(
        sequence_number: 2,
        process_type: "overreported_claim",
        line: "line_12_medicare_wages_tips",
        original: "100000.00",
        disposition: "pending",
        deltas: nil,
        status: "draft"
      )
      adj.update_columns(paired_941x_correction_id: claim.id)
      claim.update_columns(paired_941x_correction_id: adj.id)

      expect(described_class.new(claim.reload).stale?).to be(false)
    end

    it "does not mark a paired sibling stale when verified after partner submission and partner settles a line the sibling does not file" do
      adj = create_paired_seed!(
        sequence_number: 1,
        process_type: "underreported",
        line: "line_8_ss_wages",
        original: "100000.00",
        disposition: "pending",
        deltas: nil,
        status: "filed"
      )
      claim = Form941xCorrection.create!(
        company: company,
        tax_year: 2026,
        quarter: 3,
        sequence_number: 2,
        process_type: "overreported_claim",
        amendment_track: "claim",
        correction_group_id: group_id,
        paired_941x_correction_id: adj.id,
        status: "ready_to_file",
        irs_disposition: "pending",
        external_original_document_id: first_proof.id,
        external_original_reference: { "original_filed_on" => "2026-10-30", "original_form_variant" => "941" },
        line_values: { "line_12_medicare_wages_tips" => { "corrected" => "95000.00", "previously_reported" => "100000.00" } }
      )
      adj.update_columns(paired_941x_correction_id: claim.id)

      # Verify Claim AFTER Adjustment was submitted so Claim's frozen original includes both Line 8 and Line 12
      claim_baseline = described_class.new(claim).call(include_own_entries: true)
      expect(claim_baseline.original.keys).to contain_exactly("line_8_ss_wages", "line_12_medicare_wages_tips")
      claim.update_columns(
        baseline_verified_at: Time.current,
        line_values: claim.line_values.merge(
          "baseline" => claim_baseline.snapshot.merge("source" => claim.original_source_fingerprint)
        )
      )

      # Adjustment settles Line 8 — Claim (which only files Line 12) must remain non-stale
      adj.update_columns(
        irs_disposition: "applied_as_filed",
        verified_applied_deltas: { "line_8_ss_wages" => "10000.00" },
        irs_disposition_metadata: { "reference" => "Transcript", "note" => "Verified" }
      )
      expect(described_class.new(claim.reload).stale?).to be(false)
    end

    it "marks an unfiled paired sibling stale when partner settles an overlapping line, but not an already-submitted sibling" do
      adj = create_paired_seed!(
        sequence_number: 1,
        process_type: "underreported",
        line: "line_8_ss_wages",
        original: "100000.00",
        disposition: "applied_as_filed",
        deltas: { "line_8_ss_wages" => "10000.00" }
      )
      claim = create_paired_seed!(
        sequence_number: 2,
        process_type: "overreported_claim",
        line: "line_8_ss_wages",
        original: "100000.00",
        disposition: "pending",
        deltas: nil,
        status: "draft"
      )
      adj.update_columns(paired_941x_correction_id: claim.id)
      claim.update_columns(paired_941x_correction_id: adj.id)

      expect(described_class.new(claim.reload).stale?).to be(true)

      # Once the paired sibling is already actively submitted (filed, not rejected), it is not falsely marked stale
      claim.update_columns(status: "filed")
      expect(described_class.new(claim.reload).stale?).to be(false)
    end
  end
end
