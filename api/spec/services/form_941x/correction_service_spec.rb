# frozen_string_literal: true

require "rails_helper"

RSpec.describe Form941x::CorrectionService do
  include ActiveSupport::Testing::TimeHelpers

  let!(:organization) { create(:organization, status: "active") }
  let!(:company) { create(:company, organization: organization) }
  let!(:admin) { create(:user, role: :org_admin, organization: organization, company: company) }
  let(:service) { described_class.new(actor: admin) }

  around { |example| travel_to(Time.utc(2026, 12, 10, 2, 0, 0)) { example.run } } # 2026-12-10 12:00 ChST

  before { ModuleSwitch.turn_on!(company, Form941xCorrection::SWITCH_KEY, actor: admin, expected_id: nil) }

  def ss_line(corrected, previously_reported, **extra)
    { "corrected" => corrected, "previously_reported" => previously_reported }.merge(extra.stringify_keys)
  end

  def create_correction(process_type: "underreported", quarter: 3, lines: { "line_8_ss_wages" => ss_line("11000", "10000") }, **attrs)
    service.create!(company: company, attributes: { tax_year: 2026, quarter: quarter, process_type: process_type,
      line_values: lines, part4_explanation: "Bonus wages were left off the original return." }.merge(attrs))
  end

  def proof_document
    create(:client_document, company: company, uploaded_by: admin, category: "filing_evidence", visible_to_client: false,
      scan_status: "clean")
  end

  def attach_original(correction, document = proof_document)
    service.attach_evidence!(correction: correction, field: "external_original", client_document_id: document.id,
      external_original_reference: { original_filed_on: "2026-10-30", original_form_variant: "941", confirmation_number: "IRS-123" })
  end

  def prepare_for_review(correction)
    correction = attach_original(correction)
    service.verify_baseline!(correction: correction, lock_version: correction.lock_version)
  end

  def file!(correction)
    correction.update_columns(status: "filed")
    correction.reload
  end

  describe "create and quarter hold" do
    it "stores computed lines, totals, and a sequence number" do
      correction = create_correction

      expect(correction).to have_attributes(sequence_number: 1, amendment_track: "adjustment", status: "draft",
        irs_disposition: "pending", total_tax_correction: BigDecimal("124.00"), prepared_by_id: admin.id)
      expect(correction.line_values["line_8_ss_wages"]).to include("difference" => "1000.00", "tax_correction" => "124.00")
      expect(correction.line_values["totals"]).to include("line_27_total_tax_correction" => "124.00")
      expect(AuditLog.where(action: "form_941x_corrections#create", record_id: correction.id)).to exist
    end

    it "holds the quarter for both tracks until the pending correction is resolved" do
      create_correction

      expect {
        create_correction(process_type: "overreported_claim", lines: { "line_12_medicare_wages_tips" => ss_line("900", "1000") })
      }.to raise_error(described_class::Conflict, /already pending IRS disposition/)

      expect(create_correction(quarter: 2).quarter).to eq(2)
    end

    it "lets a never-submitted draft void locally to release the quarter" do
      first = create_correction
      voided = service.void!(correction: first, lock_version: first.lock_version, reason: "Started on the wrong quarter")

      expect(voided).to have_attributes(status: "voided", irs_disposition: "abandoned_unfiled", verified_applied_deltas: {})
      expect(create_correction.sequence_number).to eq(2)
    end

    it "refuses writes while the switch is off and keeps recorded IRS outcomes recordable" do
      correction = file!(create_correction)
      ModuleSwitch.turn_off!(company, Form941xCorrection::SWITCH_KEY, actor: admin,
        expected_id: CompanyModuleSwitch.open.find_by!(company_id: company.id, key: Form941xCorrection::SWITCH_KEY).id, reason: "Pause corrections")

      expect { create_correction(quarter: 2) }.to raise_error(ModuleSwitch::Off)
      expect { service.update!(correction: correction, attributes: { lock_version: correction.lock_version }) }
        .to raise_error(ModuleSwitch::Off)

      denied = service.record_disposition!(correction: correction, lock_version: correction.lock_version, disposition: "denied",
        reference: "IRS letter 105C")
      expect(denied).to have_attributes(irs_disposition: "denied", verified_applied_deltas: {})
    end

    it "refuses practice copies" do
      practice = create(:company, organization: organization, payroll_environment: "migration_rehearsal",
        migration_source_company: company, migration_rehearsal_status: "ready", test_workspace_purpose: "sandbox",
        test_workspace_expires_at: 7.days.from_now)
      expect {
        service.create!(company: practice, attributes: { tax_year: 2026, quarter: 3, process_type: "underreported",
          line_values: { "line_8_ss_wages" => ss_line("11000", "10000") } })
      }.to raise_error(described_class::ValidationError, /practice companies/)
    end

    it "requires the current lock_version for edits" do
      correction = create_correction
      expect {
        service.update!(correction: correction, attributes: { lock_version: correction.lock_version + 1, part4_explanation: "x" })
      }.to raise_error(ActiveRecord::StaleObjectError)
    end
  end

  describe "review and ready to file" do
    it "walks draft to ready and satisfies the filing amendment seam" do
      correction = prepare_for_review(create_correction)
      reviewed = service.review!(correction: correction, lock_version: correction.lock_version)
      ready = service.mark_ready!(correction: reviewed, lock_version: reviewed.lock_version)

      expect(ready.status).to eq("ready_to_file")
      expect(Form941xCorrection.ready_for_filing_amendment?(ready, filing_type: "federal_941", tax_year: 2026, quarter: 3,
        agency: "", amendment_track: "adjustment")).to be(true)
      expect(Form941xCorrection.ready_for_filing_amendment?(ready, filing_type: "federal_941", tax_year: 2026, quarter: 3,
        agency: "", amendment_track: "claim")).to be(false)
      expect(Form941xCorrection.ready_for_filing_amendment?(ready, filing_type: "w1", tax_year: 2026, quarter: 3,
        agency: "", amendment_track: "adjustment")).to be(false)
    end

    it "blocks review until Column 2 is verified against the original return" do
      correction = create_correction
      expect { service.review!(correction: correction, lock_version: correction.lock_version) }
        .to raise_error(described_class::ValidationError, /Verify Column 2/)
      expect { service.verify_baseline!(correction: correction, lock_version: correction.lock_version) }
        .to raise_error(described_class::ValidationError, /external original/)
    end

    it "blocks ready to file while manual CPA review is required" do
      correction = prepare_for_review(create_correction(process_type: "overreported_claim",
        lines: { "line_8_ss_wages" => ss_line("900", "1000") }, overreporting_recovery_kind: "mixed_or_uncertain"))
      expect(correction.manual_cpa_review_required).to be(true)
      reviewed = service.review!(correction: correction, lock_version: correction.lock_version)

      expect { service.mark_ready!(correction: reviewed, lock_version: reviewed.lock_version) }
        .to raise_error(described_class::ValidationError, /Manual CPA review/)
    end

    it "requires the unpaid assessment reference for an abatement before review" do
      correction = prepare_for_review(create_correction(process_type: "overreported_adjustment",
        lines: { "line_8_ss_wages" => ss_line("900", "1000") }, overreporting_recovery_kind: "unpaid_abatement"))
      expect { service.review!(correction: correction, lock_version: correction.lock_version) }
        .to raise_error(described_class::ValidationError, /unpaid assessment reference/)

      updated = service.update!(correction: correction, attributes: { lock_version: correction.lock_version,
        unpaid_assessment_reference: "CP504 notice 2026-11" })
      expect(service.review!(correction: updated, lock_version: updated.lock_version).status).to eq("reviewed")
    end

    it "sends an edited reviewed correction back to draft" do
      correction = prepare_for_review(create_correction)
      reviewed = service.review!(correction: correction, lock_version: correction.lock_version)
      edited = service.update!(correction: reviewed, attributes: { lock_version: reviewed.lock_version, part4_explanation: "Updated" })

      expect(edited).to have_attributes(status: "draft", reviewed_by_id: nil)
    end
  end

  describe "Adjustment bars" do
    let(:overreported_lines) { { "line_8_ss_wages" => ss_line("900", "1000") } }

    def adjustment(**attrs)
      create_correction(process_type: "overreported_adjustment", lines: overreported_lines,
        overreporting_recovery_kind: "paid_refund_or_credit", **attrs)
    end

    def settled_claim(category:, disposition: "denied")
      claim = file!(create_correction(process_type: "overreported_claim", lines: overreported_lines,
        overreporting_recovery_kind: "paid_refund_or_credit", overpayment_category_key: category))
      service.record_disposition!(correction: claim, lock_version: claim.lock_version, disposition: disposition,
        reference: "IRS notice")
    end

    it "blocks an Adjustment after a verified external Claim or an IRS impermissibility notice" do
      expect { adjustment(prior_claim_for_same_overpayment: true, prior_claim_reference: "Form 843 filed 2026-11-01") }
        .to raise_error(described_class::ValidationError, /Claim was already filed/)
      expect { adjustment(irs_adjustment_impermissible_notice: true) }
        .to raise_error(described_class::ValidationError, /IRS gave notice/)
    end

    it "blocks an Adjustment for the same overpayment as an in-app Claim but allows a distinct overpayment" do
      settled_claim(category: "ss_wage_overcollection")

      expect { adjustment(overpayment_category_key: "ss_wage_overcollection") }
        .to raise_error(described_class::ValidationError, /already claims an overpayment/)
      expect { adjustment }.to raise_error(described_class::ValidationError, /already claims an overpayment/)
      expect(adjustment(overpayment_category_key: "medicare_tip_overcollection").process_type).to eq("overreported_adjustment")
    end

    it "ignores Claims that were abandoned before filing" do
      claim = create_correction(process_type: "overreported_claim", lines: overreported_lines,
        overreporting_recovery_kind: "paid_refund_or_credit")
      service.void!(correction: claim, lock_version: claim.lock_version, reason: "Wrong process")

      expect(adjustment.process_type).to eq("overreported_adjustment")
    end
  end

  describe "void versus IRS disposition" do
    it "refuses to void a filed correction and releases the hold only on a verified terminal disposition" do
      correction = file!(create_correction)

      expect { service.void!(correction: correction, lock_version: correction.lock_version, reason: "Mistake") }
        .to raise_error(described_class::ValidationError, /cannot be voided here/)
      expect { create_correction(process_type: "overreported_claim", lines: { "line_8_ss_wages" => ss_line("900", "1000") }) }
        .to raise_error(described_class::Conflict)

      expect {
        service.record_disposition!(correction: correction, lock_version: correction.lock_version, disposition: "withdrawn_or_resolved")
      }.to raise_error(described_class::ValidationError, /withdrawal or resolution proof/)
      expect {
        service.record_disposition!(correction: correction, lock_version: correction.lock_version, disposition: "abandoned_unfiled",
          note: "Never mailed")
      }.to raise_error(described_class::ValidationError, /never filed/)
      expect {
        service.record_disposition!(correction: correction, lock_version: correction.lock_version, disposition: "partially_allowed",
          reference: "CP notice", verified_applied_deltas: { "line_8_ss_wages" => "1500" })
      }.to raise_error(described_class::ValidationError, /cannot exceed/)

      settled = service.record_disposition!(correction: correction, lock_version: correction.lock_version,
        disposition: "partially_allowed", reference: "IRS transcript 2027-01", verified_applied_deltas: { "line_8_ss_wages" => "600" })
      expect(settled).to have_attributes(irs_disposition: "partially_allowed", status: "filed",
        verified_applied_deltas: { "line_8_ss_wages" => "600.00" })
      expect(create_correction(process_type: "overreported_claim", lines: { "line_8_ss_wages" => ss_line("900", "1000") },
        overreporting_recovery_kind: "paid_refund_or_credit").sequence_number).to eq(2)
    end

    it "records abandoned_unfiled with confirmation for a submission that never reached the IRS" do
      correction = file!(create_correction)
      settled = service.record_disposition!(correction: correction, lock_version: correction.lock_version,
        disposition: "abandoned_unfiled", unfiled_confirmation: "true", note: "MeF rejected the submission; never accepted")

      expect(settled).to have_attributes(irs_disposition: "abandoned_unfiled", verified_applied_deltas: {})
      expect(settled.irs_disposition_metadata).to include("unfiled_confirmation" => true)
    end
  end

  describe "shared cumulative IRS baseline" do
    it "derives Column 2 for later corrections from the verified original plus IRS-applied deltas" do
      first = prepare_for_review(create_correction)
      first = file!(first)
      service.record_disposition!(correction: first, lock_version: first.lock_version, disposition: "applied_as_filed")
      expect(first.reload.verified_applied_deltas).to eq("line_8_ss_wages" => "1000.00")

      second = create_correction(lines: {
        "line_8_ss_wages" => ss_line("11500", "1"),
        "line_12_medicare_wages_tips" => ss_line("11500", "10000")
      })
      expect(second.line_values["line_8_ss_wages"]).to include("previously_reported" => "11000.00", "difference" => "500.00")
      expect(second.line_values["line_12_medicare_wages_tips"]).to include("previously_reported" => "10000.00")

      verified = service.verify_baseline!(correction: second, lock_version: second.lock_version)
      expect(verified.line_values["baseline"]).to eq(
        "original" => { "line_8_ss_wages" => "10000.00", "line_12_medicare_wages_tips" => "10000.00" },
        "applied" => { first.id.to_s => { "line_8_ss_wages" => "1000.00" } }
      )
    end

    it "reconciles verified deltas regardless of settlement order and returns a stale baseline conflict" do
      group = SecureRandom.uuid
      adjustment = create_correction(lines: { "line_8_ss_wages" => ss_line("11000", "10000") })
      adjustment.update_columns(correction_group_id: group)
      # Paired groups get their own orchestration later; the quarter-hold
      # trigger already admits one sibling per track, so stage it directly.
      staged = Form941xCorrection.create!(company: company, tax_year: 2026, quarter: 3, sequence_number: 2,
        process_type: "overreported_claim", amendment_track: "claim", correction_group_id: group,
        overreporting_recovery_kind: "paid_refund_or_credit", part4_explanation: "Medicare wages overreported")
      claim = service.update!(correction: staged, attributes: { lock_version: staged.lock_version,
        line_values: { "line_12_medicare_wages_tips" => ss_line("9000", "10000") } })
      claim = prepare_for_review(claim)
      adjustment = prepare_for_review(adjustment.reload)

      file!(adjustment)
      service.record_disposition!(correction: adjustment.reload, lock_version: adjustment.reload.lock_version,
        disposition: "applied_as_filed")

      expect(Form941x::BaselineResolver.new(claim.reload).stale?).to be(true)
      expect { service.review!(correction: claim, lock_version: claim.lock_version) }
        .to raise_error(described_class::StaleBaseline)

      reverified = service.verify_baseline!(correction: claim, lock_version: claim.lock_version)
      expect(Form941x::BaselineResolver.new(reverified).stale?).to be(false)
      file!(reverified)
      service.record_disposition!(correction: reverified.reload, lock_version: reverified.reload.lock_version,
        disposition: "applied_as_filed")

      later = Form941xCorrection.new(company: company, tax_year: 2026, quarter: 3)
      baseline = Form941x::BaselineResolver.new(later).call
      expect(baseline.previously_reported).to eq("line_8_ss_wages" => "11000.00", "line_12_medicare_wages_tips" => "9000.00")

      reversed_order = baseline.applied.to_a.reverse.to_h
      expect(Form941x::BaselineResolver::Baseline.new(original: baseline.original, applied: reversed_order).previously_reported)
        .to eq(baseline.previously_reported)
    end
  end

  describe "Column 1 suggestion" do
    it "maps live payroll to Corrected values only" do
      allow_any_instance_of(Form941GuAggregator).to receive(:generate).and_return(
        lines: { line5a_ss_wages: 1200.5, line5b_ss_tips: 0, line5c_medicare_wages: 1300, line5d_add_medicare_wages: 0, line3_fit_withheld: nil }
      )

      expect(service.suggest_corrected(company: company, tax_year: 2026, quarter: 3)).to eq(
        "line_8_ss_wages" => "1200.50", "line_11_ss_tips" => "0.00", "line_12_medicare_wages_tips" => "1300.00",
        "line_13_additional_medicare_wages" => "0.00"
      )
    end
  end
end
