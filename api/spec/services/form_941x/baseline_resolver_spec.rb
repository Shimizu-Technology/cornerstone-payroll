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
end
