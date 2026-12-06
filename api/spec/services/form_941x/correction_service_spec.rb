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

  def default_part2_for(process_type)
    case process_type.to_s
    when "overreported_adjustment" then { "line_4a_repaid_or_reimbursed" => true }
    when "overreported_claim" then { "line_5a_repaid_or_reimbursed" => true }
    else {}
    end
  end

  def default_cawr(tax_year: 2026)
    status = tax_year.to_i < PayrollBusinessClock.today.year ? "w2_already_accurate" : "w2_not_yet_filed"
    {
      "line_3_certified" => true,
      "w2_status" => status,
      "w2c_required" => false,
      "explanation" => "Forms W-2 for this tax year have not been filed yet or accurately report employee wages."
    }
  end

  def create_correction(process_type: "underreported", quarter: 3, lines: { "line_8_ss_wages" => ss_line("11000", "10000") }, **attrs)
    target_year = attrs[:tax_year] || 2026
    defaults = {
      tax_year: target_year,
      quarter: quarter,
      process_type: process_type,
      line_values: lines,
      part4_explanation: "Bonus wages were left off the original return.",
      amended_schedule_b: { "depositor_schedule" => "monthly" },
      part2_certifications: default_part2_for(process_type),
      cawr_w2_certification: default_cawr(tax_year: target_year)
    }
    service.create!(company: company, attributes: defaults.merge(attrs))
  end

  def proof_document
    create(:client_document, company: company, uploaded_by: admin, category: "filing_evidence", visible_to_client: false,
      scan_status: "clean")
  end

  def attach_original(correction, document = proof_document)
    service.attach_evidence!(correction: correction, field: "external_original", lock_version: correction.lock_version,
      client_document_id: document.id,
      external_original_reference: { original_filed_on: "2026-10-30", original_form_variant: "941", confirmation_number: "IRS-123" })
  end

  def settle!(correction, disposition, reference: "IRS transcript 2027-01", note: "Checked the IRS account transcript.", **options)
    service.record_disposition!(correction: correction, lock_version: correction.lock_version, disposition: disposition,
      reference: reference, note: note, **options)
  end

  def accepted_original(quarter: 3, status: "accepted")
    PayrollFilingRecord.create!(company: company, filing_type: "federal_941", tax_year: 2026, quarter: quarter,
      status: status, submitted_at: Time.current, confirmation_number: "MEF-Q#{quarter}", source_fingerprint: "a" * 64)
  end

  def replace_original!(prior)
    prior.update!(superseded_at: Time.current, lineage_preserved: true)
    PayrollFilingRecord.create!(company: company, filing_type: "federal_941", tax_year: prior.tax_year, quarter: prior.quarter,
      status: "accepted", submitted_at: Time.current, confirmation_number: "MEF-REPLACEMENT", source_fingerprint: "c" * 64,
      sequence_number: 2, supersedes_filing_record: prior, lineage_preserved: true)
  end

  # Paired groups get their own orchestration later; the quarter-hold
  # trigger already admits one sibling per track, so stage the Claim directly.
  def staged_claim(beside, lines:, sequence_number: 2)
    group = SecureRandom.uuid
    beside.update_columns(correction_group_id: group)
    staged = Form941xCorrection.create!(company: company, tax_year: 2026, quarter: 3, sequence_number: sequence_number,
      process_type: "overreported_claim", amendment_track: "claim", correction_group_id: group,
      overreporting_recovery_kind: "paid_refund_or_credit", part4_explanation: "Wages were overreported")
    service.update!(correction: staged, attributes: { lock_version: staged.lock_version, line_values: lines })
  end

  def verify!(correction)
    service.verify_baseline!(correction: correction, lock_version: correction.lock_version,
      expected_baseline_fingerprint: described_class.baseline_fingerprint(correction))
  end

  def prepare_for_review(correction)
    verify!(attach_original(correction))
  end

  def file!(correction)
    correction.update_columns(status: "filed")
    correction.reload
  end

  def file_with_mef_rejection!(correction, mef_submission_id: "MEF-SUB-001", reject_codes: [ "F941X-001" ])
    original = PayrollFilingRecord.originals.find_by(
      company_id: company.id, filing_type: "federal_941", tax_year: correction.tax_year, quarter: correction.quarter
    ) || accepted_original(quarter: correction.quarter)
    ev_doc = create(:client_document, company: company, uploaded_by: admin, category: "filing_evidence",
      visible_to_client: false, scan_status: "clean")
    attempt = PayrollFilingRecord.create!(
      company: company,
      filing_type: "federal_941",
      tax_year: correction.tax_year,
      quarter: correction.quarter,
      agency: "",
      filing_kind: "amendment",
      sequence_number: 1,
      amendment_track: correction.amendment_track,
      lineage_preserved: true,
      supersedes_filing_record: original,
      effective_baseline_filing_record: original,
      correction_group_id: correction.correction_group_id,
      status: "rejected",
      submitted_at: Time.utc(2026, 12, 10, 1, 0, 0),
      resolved_at: Time.utc(2026, 12, 10, 1, 5, 0),
      confirmation_number: mef_submission_id,
      source_fingerprint: "b" * 64
    )
    PayrollFilingEvent.create!(
      payroll_filing_record: attempt,
      company: company,
      recorded_by: admin,
      evidence_document: ev_doc,
      event_type: "submitted",
      from_status: nil,
      to_status: "submitted",
      occurred_at: Time.utc(2026, 12, 10, 1, 0, 0),
      reference_number: mef_submission_id,
      preparer_name: "Staff Preparer",
      source_fingerprint: "b" * 64,
      correction_record_type: "Form941xCorrection",
      correction_record_id: correction.id,
      idempotency_key: SecureRandom.uuid
    )
    PayrollFilingEvent.create!(
      payroll_filing_record: attempt,
      company: company,
      recorded_by: admin,
      evidence_document: ev_doc,
      event_type: "rejected",
      from_status: "submitted",
      to_status: "rejected",
      occurred_at: Time.utc(2026, 12, 10, 1, 5, 0),
      reference_number: "REJ-#{mef_submission_id}",
      preparer_name: "Staff Preparer",
      source_fingerprint: "b" * 64,
      source_snapshot: {
        "mef_rejection" => {
          "mef_processing_rejection" => true,
          "mef_submission_id" => mef_submission_id,
          "rejected_at" => "2026-12-10T01:05:00Z",
          "reject_codes" => reject_codes,
          "filing_record_id" => attempt.id
        }
      },
      idempotency_key: SecureRandom.uuid
    )
    correction.update_columns(status: "filed", amendment_filing_record_id: attempt.id)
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

      denied = settle!(correction, "denied", reference: "IRS letter 105C")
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
    it "walks draft to ready and opens the filing amendment seam once verified and certified" do
      correction = prepare_for_review(create_correction)
      reviewed = service.review!(correction: correction, lock_version: correction.lock_version)
      ready = service.mark_ready!(correction: reviewed, lock_version: reviewed.lock_version)

      expect(ready.status).to eq("ready_to_file")
      expect(Form941xCorrection.ready_for_filing_amendment?(ready, filing_type: "federal_941", tax_year: 2026, quarter: 3,
        agency: "", amendment_track: "adjustment")).to be(true)
    end

    it "rechecks manual CPA review live at mark ready across the year rollover" do
      correction = prepare_for_review(create_correction(
        cawr_w2_certification: {
          "line_3_certified" => true,
          "w2_status" => "w2_already_accurate",
          "w2c_required" => false,
          "explanation" => "Forms W-2 accurately report employee wages and taxes."
        },
        lines: {
          "line_12_medicare_wages_tips" => ss_line("260000", "250000"),
          "line_13_additional_medicare_wages" => ss_line("60000", "50000")
        }
      ))
      reviewed = service.review!(correction: correction, lock_version: correction.lock_version)
      expect(reviewed.manual_cpa_review_required).to be(false)

      travel_back
      travel_to(Time.utc(2027, 1, 5, 2, 0, 0)) # 2027-01-05 12:00 ChST: 2026 is now a prior year
      expect { service.mark_ready!(correction: reviewed, lock_version: reviewed.lock_version) }
        .to raise_error(described_class::ValidationError, /Manual CPA review is required: Line 13/)

      refreshed = reviewed.reload
      expect(refreshed).to have_attributes(status: "reviewed", manual_cpa_review_required: true)
      expect(refreshed.manual_cpa_review_reasons.join).to include("Line 13", "prior-year")
    end

    it "blocks review until Column 2 is verified against the original return" do
      correction = create_correction
      expect { service.review!(correction: correction, lock_version: correction.lock_version) }
        .to raise_error(described_class::ValidationError, /Verify Column 2/)
      expect { verify!(correction) }.to raise_error(described_class::ValidationError, /external original/)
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
      correction = prepare_for_review(create_correction(process_type: "overreported_claim",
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
      settle!(claim, disposition, reference: "IRS notice")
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

    it "normalizes overpayment categories so case or spacing cannot bypass the prior-Claim bar" do
      claim = settled_claim(category: "ss_wages")
      expect(claim.overpayment_category_key).to eq("ss_wages")

      expect { adjustment(overpayment_category_key: "SS_WAGES") }
        .to raise_error(described_class::ValidationError, /already claims an overpayment/)
      expect { adjustment(overpayment_category_key: "  SS Wages ") }
        .to raise_error(described_class::ValidationError, /already claims an overpayment/)
    end

    it "requires a distinct-overpayment note before reviewing an Adjustment beside a Claim in another category" do
      settled_claim(category: "ss_wages")
      distinct = prepare_for_review(adjustment(overpayment_category_key: "Medicare Tips"))
      expect(distinct.overpayment_category_key).to eq("medicare_tips")

      expect { service.review!(correction: distinct, lock_version: distinct.lock_version) }
        .to raise_error(described_class::ValidationError, /different overpayment category.*distinct/)

      noted = service.update!(correction: distinct, attributes: { lock_version: distinct.lock_version,
        distinct_overpayment_note: "The Claim covered Q3 tips; this Adjustment covers a separate payroll run's Medicare wages.",
        overpayment_paid_on: "2026-10-15", lookback_eligible_payment_total: "100.00" })
      expect(service.review!(correction: noted, lock_version: noted.lock_version).status).to eq("reviewed")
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

      expect { settle!(correction, "withdrawn_or_resolved", reference: nil) }
        .to raise_error(described_class::ValidationError, /withdrawal or resolution proof/)
      expect { settle!(correction, "abandoned_unfiled", reference: "MeF ack", note: "Never mailed") }
        .to raise_error(described_class::ValidationError, /never filed/)
      expect { settle!(correction, "partially_allowed", reference: "CP notice", verified_applied_deltas: { "line_8_ss_wages" => "1500" }) }
        .to raise_error(described_class::ValidationError, /cannot exceed/)
      expect { settle!(correction, "partially_allowed", verified_applied_deltas: { "line_8_ss_wages" => "100,00" }) }
        .to raise_error(described_class::ValidationError, /dollar amount such as 1,000.00/)

      settled = settle!(correction, "partially_allowed", verified_applied_deltas: { "line_8_ss_wages" => "600" })
      expect(settled).to have_attributes(irs_disposition: "partially_allowed", status: "filed",
        verified_applied_deltas: { "line_8_ss_wages" => "600.00" })
      expect(create_correction(process_type: "overreported_claim", lines: { "line_8_ss_wages" => ss_line("900", "1000") },
        overreporting_recovery_kind: "paid_refund_or_credit").sequence_number).to eq(2)
    end

    it "records abandoned_unfiled with confirmation when every attempt has a confirmed unfiled MeF processing rejection" do
      correction = file_with_mef_rejection!(create_correction, mef_submission_id: "MEF-2026-1102")
      settled = settle!(correction, "abandoned_unfiled", reference: "MeF rejection 2026-11-02", unfiled_confirmation: "true",
        note: "MeF rejected the submission; never accepted")

      expect(settled).to have_attributes(irs_disposition: "abandoned_unfiled", verified_applied_deltas: {})
      expect(settled.irs_disposition_metadata).to include(
        "unfiled_confirmation" => true,
        "reference" => "MeF rejection 2026-11-02",
        "attempt_ids" => [ correction.amendment_filing_record_id ],
        "mef_submission_ids" => [ "MEF-2026-1102" ],
        "reject_codes" => [ "F941X-001" ]
      )
    end

    it "refuses every outcome without verification proof and records the notice date" do
      correction = file!(create_correction)

      expect { settle!(correction, "applied_as_filed", reference: nil) }
        .to raise_error(described_class::ValidationError, /IRS notice, transcript, or letter reference/)
      expect { settle!(correction, "denied", reference: "   ") }
        .to raise_error(described_class::ValidationError, /IRS notice, transcript, or letter reference/)
      expect { settle!(correction, "applied_as_filed", note: nil) }
        .to raise_error(described_class::ValidationError, /date, or explain how you verified/)
      expect { settle!(correction, "denied", note: nil, disposition_date: "2026-12-11") }
        .to raise_error(described_class::ValidationError, /cannot be in the future/)
      expect { settle!(correction, "denied", note: nil, disposition_date: "2026-13-40") }
        .to raise_error(described_class::ValidationError, /valid date/)
      expect(correction.reload.irs_disposition).to eq("pending")

      settled = settle!(correction, "denied", reference: "Letter 105C", note: nil, disposition_date: "2026-12-01")
      expect(settled.irs_disposition_metadata).to eq("reference" => "Letter 105C", "notice_date" => "2026-12-01")
    end
  end

  describe "shared cumulative IRS baseline" do
    it "derives Column 2 for later corrections from the verified original plus IRS-applied deltas" do
      first = prepare_for_review(create_correction)
      first = file!(first)
      settle!(first, "applied_as_filed")
      expect(first.reload.verified_applied_deltas).to eq("line_8_ss_wages" => "1000.00")

      second = create_correction(lines: {
        "line_8_ss_wages" => ss_line("11500", "1"),
        "line_12_medicare_wages_tips" => ss_line("11500", "10000")
      })
      expect(second.line_values["line_8_ss_wages"]).to include("previously_reported" => "11000.00", "difference" => "500.00")
      expect(second.line_values["line_12_medicare_wages_tips"]).to include("previously_reported" => "10000.00")

      verified = verify!(second)
      expect(verified.line_values["baseline"]).to eq(
        "original" => { "line_8_ss_wages" => "10000.00", "line_12_medicare_wages_tips" => "10000.00" },
        "applied" => { first.id.to_s => { "line_8_ss_wages" => "1000.00" } },
        # The second correction relies on the first's verified original, so it has no source of its own.
        "source" => nil
      )
    end

    it "reconciles verified deltas regardless of settlement order, keeps disjoint paired lines fresh, and flags overlapping stale baselines" do
      group = SecureRandom.uuid
      adjustment = create_correction(lines: { "line_8_ss_wages" => ss_line("11000", "10000") })
      adjustment.update_columns(correction_group_id: group)
      staged = Form941xCorrection.create!(company: company, tax_year: 2026, quarter: 3, sequence_number: 2,
        process_type: "overreported_claim", amendment_track: "claim", correction_group_id: group,
        paired_941x_correction_id: adjustment.id,
        overreporting_recovery_kind: "paid_refund_or_credit", overpayment_paid_on: Date.new(2026, 10, 30),
        lookback_eligible_payment_total: BigDecimal("5000.00"),
        amended_schedule_b: { "depositor_schedule" => "monthly" },
        part2_certifications: { "line_5a_repaid_or_reimbursed" => true },
        cawr_w2_certification: {
          "line_3_certified" => true,
          "w2_status" => "w2_not_yet_filed",
          "w2c_required" => false,
          "explanation" => "Current-year 2026 Forms W-2 not yet filed."
        },
        part4_explanation: "Medicare wages overreported")
      adjustment.update_columns(paired_941x_correction_id: staged.id)
      claim = service.update!(correction: staged, attributes: { lock_version: staged.lock_version,
        line_values: { "line_12_medicare_wages_tips" => ss_line("9000", "10000") } })
      claim = prepare_for_review(claim)
      adjustment = prepare_for_review(adjustment.reload)

      file!(adjustment)
      settle!(adjustment.reload, "applied_as_filed")

      # Disjoint paired sibling (Line 12) is NOT falsely marked stale when Line 8 settles
      expect(Form941x::BaselineResolver.new(claim.reload).stale?).to be(false)
      reviewed_claim = service.review!(correction: claim, lock_version: claim.lock_version)
      file!(reviewed_claim)
      settle!(reviewed_claim.reload, "applied_as_filed")

      later = Form941xCorrection.new(company: company, tax_year: 2026, quarter: 3)
      baseline = Form941x::BaselineResolver.new(later).call
      expect(baseline.previously_reported).to eq("line_8_ss_wages" => "11000.00", "line_12_medicare_wages_tips" => "9000.00")

      reversed_order = baseline.applied.to_a.reverse.to_h
      expect(Form941x::BaselineResolver::Baseline.new(original: baseline.original, applied: reversed_order).previously_reported)
        .to eq(baseline.previously_reported)

      # Overlapping line in another quarter DOES mark an unfiled paired sibling stale
      overlap_group = SecureRandom.uuid
      overlap_adj = create_correction(quarter: 2, lines: { "line_8_ss_wages" => ss_line("11000", "10000") })
      overlap_adj.update_columns(correction_group_id: overlap_group)
      overlap_claim = Form941xCorrection.create!(company: company, tax_year: 2026, quarter: 2, sequence_number: 2,
        process_type: "overreported_claim", amendment_track: "claim", correction_group_id: overlap_group,
        paired_941x_correction_id: overlap_adj.id,
        overreporting_recovery_kind: "paid_refund_or_credit", part4_explanation: "SS wages overreported")
      overlap_adj.update_columns(paired_941x_correction_id: overlap_claim.id)
      overlap_claim = service.update!(correction: overlap_claim, attributes: { lock_version: overlap_claim.lock_version,
        line_values: { "line_8_ss_wages" => ss_line("9000", "10000") } })
      overlap_claim = prepare_for_review(overlap_claim)
      overlap_adj = prepare_for_review(overlap_adj.reload)

      file!(overlap_adj)
      settle!(overlap_adj.reload, "applied_as_filed")

      expect(Form941x::BaselineResolver.new(overlap_claim.reload).stale?).to be(true)
      expect { service.review!(correction: overlap_claim, lock_version: overlap_claim.lock_version) }
        .to raise_error(described_class::StaleBaseline)
      reverified = verify!(overlap_claim)
      expect(Form941x::BaselineResolver.new(reverified).stale?).to be(false)
    end
  end

  describe "Column 2 entry and baseline source binding" do
    it "refuses a blank Column 2 on a first correction but accepts an explicit 0.00" do
      expect { create_correction(lines: { "line_8_ss_wages" => { "corrected" => "1100" } }) }
        .to raise_error(described_class::ValidationError, /Line 8: enter Column 2.*Enter 0.00/)
      expect { create_correction(lines: { "line_8_ss_wages" => ss_line("1100", " ") }) }
        .to raise_error(described_class::ValidationError, /Line 8: enter Column 2/)

      correction = create_correction(lines: { "line_8_ss_wages" => ss_line("1100", "0.00") })
      expect(correction.line_values["line_8_ss_wages"]).to include("previously_reported" => "0.00", "difference" => "1100.00")
    end

    it "clears a verified Column 2 when the external original proof is replaced" do
      correction = prepare_for_review(create_correction)
      reviewed = service.review!(correction: correction, lock_version: correction.lock_version)
      expect(reviewed.line_values.dig("baseline", "source")).to start_with("external:")

      replaced = attach_original(reviewed)
      expect(replaced).to have_attributes(status: "draft", baseline_verified_at: nil, baseline_verified_by_id: nil)
      expect(replaced.line_values).not_to have_key("baseline")

      revised = service.update!(correction: replaced, attributes: { lock_version: replaced.lock_version,
        line_values: { "line_8_ss_wages" => ss_line("11000", "10500") } })
      expect(revised.line_values["line_8_ss_wages"]).to include("previously_reported" => "10500.00", "difference" => "500.00")
      expect(described_class.readiness(revised)[:blockers].join).to include("Verify Column 2")
    end

    it "switches a draft from external proof to the accepted in-app original, keeping the old proof downloadable" do
      original = accepted_original
      correction = prepare_for_review(create_correction)
      external_id = correction.external_original_document_id

      switched = service.update!(correction: correction, attributes: { lock_version: correction.lock_version,
        original_filing_record_id: original.id })
      expect(switched).to have_attributes(original_filing_record_id: original.id, external_original_document_id: nil,
        external_original_reference: nil, baseline_verified_at: nil)
      expect(ClientDocument.find(external_id).evidence_retained).to be(true)
      expect(described_class.evidence_history(switched).last).to include("field" => "external_original",
        "previous_document_id" => external_id, "new_document_id" => nil)
      expect(described_class.downloadable_document_for(correction: switched, document_id: external_id)&.id).to eq(external_id)

      reverified = verify!(switched)
      expect(reverified.line_values.dig("baseline", "source")).to eq("filing_record:#{original.id}")
      expect(described_class.eligible_original_filing_records(company).map(&:id)).to eq([ original.id ])
    end

    it "never lets a voided draft seed the quarter's verified Column 2" do
      voided = prepare_for_review(create_correction(lines: { "line_8_ss_wages" => ss_line("11000", "10000") }))
      service.void!(correction: voided, lock_version: voided.lock_version, reason: "Wrong filed amount")

      later = create_correction(lines: { "line_8_ss_wages" => ss_line("13000", "12000") })
      expect(later.line_values["line_8_ss_wages"]).to include("previously_reported" => "12000.00", "difference" => "1000.00")
      expect(Form941x::BaselineResolver.new(later).call.original).to eq({})
    end
  end

  describe "evidence optimistic locking" do
    it "requires the current lock_version to attach or replace proof" do
      correction = create_correction
      document = proof_document
      reference = { original_filed_on: "2026-10-30", original_form_variant: "941" }

      expect {
        service.attach_evidence!(correction: correction, field: "external_original", lock_version: nil, client_document_id: document.id,
          external_original_reference: reference)
      }.to raise_error(described_class::ValidationError, /lock_version is required/)
      expect {
        service.attach_evidence!(correction: correction, field: "external_original", lock_version: correction.lock_version + 1,
          client_document_id: document.id, external_original_reference: reference)
      }.to raise_error(ActiveRecord::StaleObjectError)
      expect(correction.reload.external_original_document_id).to be_nil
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

  describe "IRS outcome proof" do
    it "accepts only string proof fields and an explicit affirmative unfiled confirmation" do
      correction = file_with_mef_rejection!(create_correction)

      expect { settle!(correction, "denied", reference: {}) }.to raise_error(described_class::ValidationError, /reference must be text/)
      expect { settle!(correction, "denied", reference: [ "Letter 105C" ]) }
        .to raise_error(described_class::ValidationError, /reference must be text/)
      expect { settle!(correction, "denied", note: {}) }.to raise_error(described_class::ValidationError, /verification note must be text/)
      expect { settle!(correction, "denied", note: nil, disposition_date: { "date" => "2026-12-01" }) }
        .to raise_error(described_class::ValidationError, /valid date/)
      [ "false ", "no", "1", false, nil ].each do |confirmation|
        expect {
          settle!(correction, "abandoned_unfiled", reference: "MeF rejection", note: "MeF rejected it", unfiled_confirmation: confirmation)
        }.to raise_error(described_class::ValidationError, /Confirm the form was never filed/), confirmation.inspect
      end
      expect(correction.reload.irs_disposition).to eq("pending")

      settled = settle!(correction, "abandoned_unfiled", reference: "MeF rejection", note: "MeF rejected it", unfiled_confirmation: true)
      expect(settled.irs_disposition_metadata).to include("unfiled_confirmation" => true)
    end

    it "checks numeric IRS-allowed deltas for whole cents and range before rounding" do
      correction = file!(create_correction)

      [ 765.432, 999_999_999_999.994 ].each do |amount|
        expect { settle!(correction, "partially_allowed", verified_applied_deltas: { "line_8_ss_wages" => amount }) }
          .to raise_error(described_class::ValidationError, /dollar amount such as 1,000.00/), amount.to_s
      end
      settled = settle!(correction, "partially_allowed", verified_applied_deltas: { "line_8_ss_wages" => 600.5 })
      expect(settled.verified_applied_deltas).to eq("line_8_ss_wages" => "600.50")
    end
  end

  describe "Column 2 seeding and staleness" do
    it "lets the earliest submitted same-source seed govern and marks a later differing verification stale" do
      document = proof_document
      first = verify!(attach_original(create_correction, document)) # Column 2 verified at 10,000
      second = staged_claim(first, lines: { "line_8_ss_wages" => ss_line("8500", "9000") })
      second = verify!(attach_original(second, document)) # same source, verified at 9,000
      expect(second.original_source_fingerprint).to eq(first.original_source_fingerprint)
      expect(Form941x::BaselineResolver.new(second).stale?).to be(false)

      file!(first)
      expect(Form941x::BaselineResolver.new(second.reload).stale?).to be(true)
      expect { service.review!(correction: second, lock_version: second.lock_version) }
        .to raise_error(described_class::StaleBaseline)
      expect(Form941x::BaselineResolver.new(first.reload).stale?).to be(false)

      second.update_columns(status: "filed")
      expect(Form941x::BaselineResolver.new(first.reload).stale?).to be(false)
    end

    it "verifies a different original source on its own after a prior correction settled with no IRS change" do
      prior = file!(prepare_for_review(create_correction)) # Column 2 verified at 10,000
      settle!(prior, "denied", reference: "Letter 105C")

      correction = create_correction(lines: { "line_8_ss_wages" => ss_line("13000", "12000") })
      correction = attach_original(correction) # corrected proof: a different file and source
      expect(correction.original_source_fingerprint).not_to eq(prior.reload.original_source_fingerprint)

      preview = service.preview(company: company, attributes: { line_values: { "line_8_ss_wages" => ss_line("13000", "12000") } },
        correction_id: correction.id)
      expect(preview[:baseline].previously_reported).to eq({})
      expect(preview[:result].lines["line_8_ss_wages"]).to include("previously_reported" => "12000.00")

      updated = service.update!(correction: correction, attributes: { lock_version: correction.lock_version,
        line_values: { "line_8_ss_wages" => ss_line("13000", "12000") } })
      verified = verify!(updated)
      expect(verified.line_values["line_8_ss_wages"]).to include("previously_reported" => "12000.00", "difference" => "1000.00")
      expect(verified.line_values.dig("baseline", "original")).to eq("line_8_ss_wages" => "12000.00")
      expect(Form941x::BaselineResolver.new(verified).stale?).to be(false)
    end

    it "refuses to verify Column 2 against a baseline that changed after it was loaded" do
      prior = file!(prepare_for_review(create_correction(lines: { "line_8_ss_wages" => ss_line("1100", "1000") })))
      claim = staged_claim(prior, lines: { "line_8_ss_wages" => ss_line("900", "1") })
      expect(claim.line_values["line_8_ss_wages"]).to include("previously_reported" => "1000.00")
      loaded = described_class.baseline_fingerprint(claim)

      settle!(prior, "applied_as_filed") # the IRS applied +100, so Column 2 is now 1,100
      expect {
        service.verify_baseline!(correction: claim, lock_version: claim.lock_version, expected_baseline_fingerprint: loaded)
      }.to raise_error(described_class::StaleBaseline, /baseline changed after you loaded/)
      expect {
        service.verify_baseline!(correction: claim, lock_version: claim.lock_version, expected_baseline_fingerprint: nil)
      }.to raise_error(described_class::ValidationError, /expected_baseline_fingerprint is required/)
      expect(claim.reload.baseline_verified_at).to be_nil

      verified = verify!(claim)
      expect(verified.line_values["line_8_ss_wages"]).to include("previously_reported" => "1100.00", "difference" => "-200.00")
    end

    it "previews an edit under the same Column 2 rules as saving it" do
      verified = prepare_for_review(create_correction) # Column 2 frozen at 10,000
      edits = [
        { line_values: { "line_8_ss_wages" => ss_line("11500", "9999") } },
        { line_values: { "line_8_ss_wages" => ss_line("11500", "9999"), "line_12_medicare_wages_tips" => ss_line("11500", "10000") } },
        { original_filing_record_id: accepted_original.id }
      ]

      edits.each do |attributes|
        current = verified.reload
        preview = service.preview(company: company, attributes: attributes, correction_id: current.id)
        saved = service.update!(correction: current, attributes: attributes.merge(lock_version: current.lock_version))

        expect(preview[:result].line_values).to eq(saved.line_values.except("baseline")), attributes.inspect
        expect(preview[:baseline_verified]).to eq(saved.baseline_verified_at.present?), attributes.inspect
        saved.update_columns(baseline_verified_at: verified.baseline_verified_at, line_values: verified.line_values,
          original_filing_record_id: nil, external_original_document_id: verified.external_original_document_id,
          external_original_reference: verified.external_original_reference)
      end
      expect(service.preview(company: company, attributes: edits.first, correction_id: verified.id)[:result]
        .lines["line_8_ss_wages"]).to include("previously_reported" => "10000.00")
      expect { service.preview(company: company, attributes: {}, correction_id: 0) }.to raise_error(described_class::NotFound)
    end
  end

  describe "linked in-app original" do
    it "refuses verify, review, and ready to file once the linked original was replaced" do
      original = accepted_original(status: "accepted_with_errors")
      correction = verify!(create_correction(original_filing_record_id: original.id))
      reviewed = service.review!(correction: correction, lock_version: correction.lock_version)

      replace_original!(original)
      expect { service.mark_ready!(correction: reviewed, lock_version: reviewed.lock_version) }
        .to raise_error(described_class::ValidationError, /Link the replacement original/)
      expect(described_class.readiness(reviewed.reload)[:blockers]).to include(described_class::LINKED_ORIGINAL_MESSAGE)

      draft = service.update!(correction: reviewed, attributes: { lock_version: reviewed.lock_version, part4_explanation: "Edited" })
      expect { service.review!(correction: draft, lock_version: draft.lock_version) }
        .to raise_error(described_class::ValidationError, /Link the replacement original/)
      expect { verify!(draft) }.to raise_error(described_class::ValidationError, /Link the replacement original/)
      expect { draft.update!(status: "reviewed") }.to raise_error(ActiveRecord::RecordInvalid, /accepted Form 941 original/)
    end
  end

  describe "Form 941-SS originals" do
    let(:ss_reference) { { original_filed_on: "2024-01-30", original_form_variant: "941_ss" } }

    it "refuses U.S. income tax withholding lines for a Q4 2023 Form 941-SS original" do
      opted_in = create_correction(tax_year: 2023, quarter: 4, includes_us_fit_withholding: true, lines: {
        "line_7_fit_withheld" => ss_line("100", "0"), "line_8_ss_wages" => ss_line("11000", "10000")
      })
      expect {
        service.attach_evidence!(correction: opted_in, field: "external_original", lock_version: opted_in.lock_version,
          client_document_id: proof_document.id, external_original_reference: ss_reference)
      }.to raise_error(described_class::ValidationError, /do not apply to a Form 941-SS original/)

      service.void!(correction: opted_in, lock_version: opted_in.reload.lock_version, reason: "Wrong form")
      correction = create_correction(tax_year: 2023, quarter: 4)
      correction = service.attach_evidence!(correction: correction, field: "external_original", lock_version: correction.lock_version,
        client_document_id: proof_document.id, external_original_reference: ss_reference)
      expect {
        service.update!(correction: correction, attributes: { lock_version: correction.lock_version, includes_us_fit_withholding: true,
          line_values: { "line_7_fit_withheld" => ss_line("100", "0"), "line_8_ss_wages" => ss_line("11000", "10000") } })
      }.to raise_error(described_class::ValidationError, /do not apply to a Form 941-SS original/)
      preview = service.preview(company: company, attributes: { includes_us_fit_withholding: true }, correction_id: correction.id)
      expect(preview[:result].errors).to include(Form941x::Calculator::FORM_941SS_FIT_MESSAGE)
    end

    it "refuses a Form 941-SS original for 2024 and later quarters, which file Form 941" do
      correction = create_correction
      expect {
        service.attach_evidence!(correction: correction, field: "external_original", lock_version: correction.lock_version,
          client_document_id: proof_document.id, external_original_reference: { original_filed_on: "2026-10-30", original_form_variant: "941_ss" })
      }.to raise_error(described_class::ValidationError, /Form 941-SS was discontinued after 2023/)
      expect(correction.reload.external_original_reference).to be_nil

      correction.external_original_reference = { "original_filed_on" => "2026-10-30", "original_form_variant" => "941_ss" }
      expect(correction).not_to be_valid
      expect(correction.errors[:external_original_reference].join).to include("discontinued after 2023")
    end

    it "keeps the Form 941-SS Lines 6-7 bar on a follow-up that inherits a settled Q4 2023 Form 941-SS source" do
      first = create_correction(tax_year: 2023, quarter: 4)
      first = service.attach_evidence!(correction: first, field: "external_original", lock_version: first.lock_version,
        client_document_id: proof_document.id, external_original_reference: ss_reference)
      first = file!(verify!(first))
      settle!(first, "applied_as_filed")

      follow_up_attrs = { tax_year: 2023, quarter: 4, includes_us_fit_withholding: true, lines: {
        "line_7_fit_withheld" => ss_line("100", "0"), "line_8_ss_wages" => ss_line("12000", "")
      } }
      expect { create_correction(**follow_up_attrs) }
        .to raise_error(described_class::ValidationError, /do not apply to a Form 941-SS original/)

      preview = service.preview(company: company, attributes: { tax_year: 2023, quarter: 4, process_type: "underreported",
        includes_us_fit_withholding: true, line_values: follow_up_attrs[:lines] })
      expect(preview[:result].errors).to include(Form941x::Calculator::FORM_941SS_FIT_MESSAGE)

      follow_up = create_correction(tax_year: 2023, quarter: 4, lines: { "line_8_ss_wages" => ss_line("12000", "") })
      expect(described_class.original_form_variant(follow_up)).to eq("941_ss")
      expect {
        service.update!(correction: follow_up, attributes: { lock_version: follow_up.lock_version, includes_us_fit_withholding: true,
          line_values: follow_up_attrs[:lines] })
      }.to raise_error(described_class::ValidationError, /do not apply to a Form 941-SS original/)
    end
  end

  describe "inherited in-app originals" do
    it "refuses verify, review, and ready to file once an inherited in-app original is superseded" do
      original = accepted_original(status: "accepted_with_errors")
      first = create_correction
      first = service.update!(correction: first, attributes: { lock_version: first.lock_version, original_filing_record_id: original.id })
      first = file!(verify!(first))
      settle!(first, "applied_as_filed")

      follow_up = create_correction(lines: { "line_8_ss_wages" => ss_line("12000", "") })
      expect(follow_up.original_filing_record_id).to be_nil
      follow_up = verify!(follow_up)
      follow_up = service.review!(correction: follow_up, lock_version: follow_up.lock_version)
      expect(follow_up.status).to eq("reviewed")

      replace_original!(original)
      expect(described_class.source_original_current?(follow_up.reload)).to be(false)
      expect(described_class.readiness(follow_up)[:blockers]).to include(described_class::LINKED_ORIGINAL_MESSAGE)
      expect { service.mark_ready!(correction: follow_up, lock_version: follow_up.lock_version) }
        .to raise_error(described_class::ValidationError, /Link the replacement original/)

      draft = service.update!(correction: follow_up, attributes: { lock_version: follow_up.reload.lock_version, part4_explanation: "Edited" })
      expect { service.review!(correction: draft, lock_version: draft.lock_version) }
        .to raise_error(described_class::ValidationError, /Link the replacement original/)
      expect { verify!(draft) }.to raise_error(described_class::ValidationError, /Link the replacement original/)
    end
  end

  describe "governing seeds after a $0 settlement on a different original" do
    it "never resurrects a denied seed's Column 2 once a later correction on replacement proof settles with a delta" do
      replacement_proof = proof_document
      denied = file!(prepare_for_review(create_correction(lines: { "line_8_ss_wages" => ss_line("11000", "10000") })))
      settle!(denied, "denied")

      # Staff switch to the replacement proof, then enter its Column 2.
      applied = attach_original(create_correction(lines: { "line_8_ss_wages" => ss_line("13000", "") }), replacement_proof)
      applied = service.update!(correction: applied, attributes: { lock_version: applied.lock_version,
        line_values: { "line_8_ss_wages" => ss_line("13000", "12000") } })
      applied = file!(verify!(applied))
      expect(applied.line_values.dig("line_8_ss_wages", "previously_reported")).to eq("12000.00")
      settle!(applied, "applied_as_filed")
      expect(applied.reload.verified_applied_deltas).to eq("line_8_ss_wages" => "1000.00")

      inheriting = create_correction(lines: { "line_8_ss_wages" => ss_line("14000", "") })
      expect(inheriting.line_values.dig("line_8_ss_wages", "previously_reported")).to eq("13000.00")
      expect(Form941x::BaselineResolver.new(inheriting).inherited_source).to eq(applied)

      same_source = verify!(attach_original(inheriting, replacement_proof))
      expect(same_source.line_values.dig("line_8_ss_wages", "previously_reported")).to eq("13000.00")
      expect(same_source.line_values.dig("baseline", "original")).to eq("line_8_ss_wages" => "12000.00")
      expect(Form941x::BaselineResolver.new(same_source).stale?).to be(false)
    end
  end

  describe "seeded lines for a correction that inherits replacement proof" do
    it "keeps a line the inherited source never covered out of an earlier $0 denied seed on a different return" do
      replacement_proof = proof_document
      denied = file!(prepare_for_review(create_correction(lines: { "line_12_medicare_wages_tips" => ss_line("12000", "11000") })))
      settle!(denied, "denied")

      applied = attach_original(create_correction(lines: { "line_8_ss_wages" => ss_line("13000", "12000") }), replacement_proof)
      applied = file!(verify!(applied))
      settle!(applied, "applied_as_filed")
      expect(applied.reload.verified_applied_deltas).to eq("line_8_ss_wages" => "1000.00")

      inheriting = create_correction(lines: { "line_12_medicare_wages_tips" => ss_line("16000", "15000") })
      expect(Form941x::BaselineResolver.new(inheriting).inherited_source).to eq(applied)
      expect(inheriting.line_values["line_12_medicare_wages_tips"])
        .to include("previously_reported" => "15000.00", "tax_correction" => "29.00")
    end
  end

  describe "editing a verified draft after its Column 2 went stale" do
    it "recalculates a mixed split against the live Column 2 and sends the draft back for verification" do
      seed = file!(prepare_for_review(create_correction(lines: { "line_8_ss_wages" => ss_line("1100", "1000") })))
      mixed = { "share_split" => "mixed", "employee_share_wage_delta" => "-40" }
      claim = staged_claim(seed, lines: { "line_8_ss_wages" => ss_line("900", "1000", **mixed, employer_share_wage_delta: "-100") })
      claim = verify!(attach_original(claim))
      expect(claim.line_values.dig("baseline", "original")).to eq("line_8_ss_wages" => "1000.00")

      settle!(seed, "applied_as_filed")
      expect(Form941x::BaselineResolver.new(claim.reload).stale?).to be(true)
      stale_lines = { "line_8_ss_wages" => ss_line("900", "1000", **mixed, employer_share_wage_delta: "-200") }
      preview = service.preview(company: company, attributes: { line_values: stale_lines }, correction_id: claim.id)
      expect(preview[:result].errors).to be_empty

      edited = service.update!(correction: claim, attributes: { lock_version: claim.lock_version, line_values: stale_lines })
      expect(edited.baseline_verified_at).to be_nil
      expect(edited.baseline_verified_by_id).to be_nil
      expect(edited.line_values).not_to have_key("baseline")
      expect(edited.line_values["line_8_ss_wages"]).to include("previously_reported" => "1100.00", "difference" => "-200.00")

      verified = verify!(edited)
      expect(verified.baseline_verified_at).to be_present
      expect(verified.line_values.dig("line_8_ss_wages", "previously_reported")).to eq("1100.00")
      expect(Form941x::BaselineResolver.new(verified).stale?).to be(false)
    end
  end

  describe "staff-supplied Column 2 on a seeded line" do
    it "rejects malformed precision before the seeded Column 2 replaces it" do
      seed = file!(prepare_for_review(create_correction))
      settle!(seed, "applied_as_filed")
      follow_up = create_correction(lines: { "line_8_ss_wages" => ss_line("12000", "11000.00") })
      expect(follow_up.line_values.dig("line_8_ss_wages", "previously_reported")).to eq("11000.00")

      [ "11000.001", "abc", "1,00,0" ].each do |bad|
        expect {
          service.update!(correction: follow_up, attributes: { lock_version: follow_up.lock_version,
            line_values: { "line_8_ss_wages" => ss_line("12000", bad) } })
        }.to raise_error(described_class::ValidationError, /Line 8: Column 2 must be a dollar amount/)
      end
      preview = service.preview(company: company, attributes: { line_values: { "line_8_ss_wages" => ss_line("12000", "11000.001") } },
        correction_id: follow_up.id)
      expect(preview[:result].errors.join).to include("Line 8: Column 2 must be a dollar amount")
    end
  end

  describe "live Column 2 on detail" do
    def detail_baseline(correction)
      Form941x::Serializer.baseline_payload(correction.reload)
    end

    it "shows the live Column 2 Verify Column 2 would freeze once a sibling settles after the draft saved Column 2" do
      seed = file!(prepare_for_review(create_correction))
      claim = staged_claim(seed, lines: { "line_8_ss_wages" => ss_line("9000", "") })
      expect(claim.line_values.dig("line_8_ss_wages", "previously_reported")).to eq("10000.00")
      before = detail_baseline(claim)
      expect(before).to include(pending_verification_lines: { "line_8_ss_wages" => "10000.00" },
        stored_column2_differs_from_live_baseline: false)

      settle!(seed, "applied_as_filed")
      after = detail_baseline(claim)
      expect(after).to include(pending_verification_lines: { "line_8_ss_wages" => "11000.00" },
        stored_column2_differs_from_live_baseline: true)
      expect(after[:fingerprint]).not_to eq(before[:fingerprint])
      expect(after[:fingerprint]).to eq(described_class.baseline_fingerprint(claim))

      expect {
        service.verify_baseline!(correction: claim, lock_version: claim.lock_version, expected_baseline_fingerprint: before[:fingerprint])
      }.to raise_error(described_class::StaleBaseline)
      reloaded = detail_baseline(claim)
      expect(reloaded[:pending_verification_lines]).to eq("line_8_ss_wages" => "11000.00")

      claim = attach_original(claim.reload)
      verified = service.verify_baseline!(correction: claim, lock_version: claim.lock_version,
        expected_baseline_fingerprint: detail_baseline(claim)[:fingerprint])
      expect(verified.line_values.dig("line_8_ss_wages", "previously_reported")).to eq("11000.00")
      expect(detail_baseline(verified)).to include(stored_column2_differs_from_live_baseline: false)
    end
  end

  describe "Part 1 line rules" do
    it "never stores or freezes all-zero Lines 6-7 placeholders before the opt-in" do
      correction = prepare_for_review(create_correction(lines: {
        "line_6_fit_wages" => ss_line("0", "0.00"), "line_7_fit_withheld" => ss_line("", ""),
        "line_8_ss_wages" => ss_line("11000", "10000")
      }))

      expect(correction.line_values.keys).to contain_exactly("line_8_ss_wages", "totals", "baseline")
      expect(correction.line_values.dig("baseline", "original").keys).to eq(%w[line_8_ss_wages])
      kept = service.update!(correction: correction, attributes: { lock_version: correction.lock_version,
        line_values: { "line_6_fit_wages" => ss_line("0", "0"), "line_8_ss_wages" => ss_line("11000", "10000") } })
      expect(kept.baseline_verified_at).to be_present
    end

    it "files a prior-year wage-only decrease beside an underreported increase and a 1-cent rounding change" do
      mixed = service.create!(company: company, attributes: { tax_year: 2025, quarter: 4, process_type: "underreported",
        line_values: { "line_8_ss_wages" => ss_line("1100", "1000"),
                       "line_13_additional_medicare_wages" => ss_line("20000", "20100", additional_medicare_wage_only: true) } })
      expect(mixed.total_tax_correction).to eq(BigDecimal("12.40"))

      rounding = create_correction(quarter: 2, lines: { "line_8_ss_wages" => ss_line("1000.01", "1000.00") })
      expect(rounding).to have_attributes(process_type: "underreported", total_tax_correction: BigDecimal("0"))
    end

    it "clears the recovery kind on a $0.00 Adjustment and does not ask for one before review" do
      correction = service.create!(company: company, attributes: { tax_year: 2025, quarter: 4, process_type: "overreported_adjustment",
        overreporting_recovery_kind: "paid_refund_or_credit", part4_explanation: "Additional Medicare wages were overstated.",
        amended_schedule_b: { "depositor_schedule" => "monthly" },
        part2_certifications: { "line_4c_not_withheld" => true },
        cawr_w2_certification: default_cawr(tax_year: 2025),
        line_values: { "line_13_additional_medicare_wages" => ss_line("20000", "21000", additional_medicare_wage_only: true) } })

      expect(correction.overreporting_recovery_kind).to be_nil
      expect(described_class.readiness(correction)[:blockers].join).not_to include("recovers paid tax")
      expect(service.review!(correction: verify!(attach_original(correction)), lock_version: correction.reload.lock_version).status)
        .to eq("reviewed")
    end

    it "routes a 2012 correction to manual CPA review and refuses ready to file" do
      correction = service.create!(company: company, attributes: { tax_year: 2012, quarter: 2, process_type: "underreported",
        part4_explanation: "Wages were left off.",
        amended_schedule_b: { "depositor_schedule" => "monthly" },
        cawr_w2_certification: default_cawr(tax_year: 2012),
        line_values: { "line_8_ss_wages" => ss_line("1100", "1000") } })
      expect(correction).to have_attributes(manual_cpa_review_required: true)
      expect(correction.manual_cpa_review_reasons).to include(
        "Tax year 2012 is outside the built-in FICA rate/wage-base table and requires manual CPA review"
      )

      correction = prepare_for_review(correction)
      reviewed = service.review!(correction: correction, lock_version: correction.lock_version)
      expect { service.mark_ready!(correction: reviewed, lock_version: reviewed.lock_version) }
        .to raise_error(described_class::ValidationError, /Manual CPA review is required: Tax year 2012/)
      expect(reviewed.reload.status).to eq("reviewed")
    end
  end

  describe "statute clocks" do
    let(:decrease) { { "line_8_ss_wages" => ss_line("9000", "10000") } }

    def attach_late_original(correction, filed_on:)
      service.attach_evidence!(correction: correction, field: "external_original", lock_version: correction.lock_version,
        client_document_id: proof_document.id,
        external_original_reference: { original_filed_on: filed_on, original_form_variant: "941" })
    end

    it "stores the computed statute dates on save" do
      correction = create_correction

      expect(correction).to have_attributes(three_year_expires_on: Date.new(2030, 4, 15),
        assessment_statute_expires_on: Date.new(2030, 4, 15), two_year_payment_expires_on: nil, refund_statute_expires_on: nil)

      claim = create_correction(quarter: 2, process_type: "overreported_claim", lines: decrease,
        overreporting_recovery_kind: "paid_refund_or_credit", overpayment_paid_on: "2026-07-15")
      expect(claim).to have_attributes(two_year_payment_expires_on: Date.new(2029, 4, 17),
        refund_statute_expires_on: Date.new(2030, 4, 15))
    end

    # J1.2(a): original filed late 3 years minus 45 days ago; tax paid 2 years minus 45 days ago.
    it "blocks the Adjustment inside 90 days once the filing date is known and files the Claim against the verified in-window payment" do
      late_original = PayrollFilingRecord.create!(company: company, filing_type: "federal_941", tax_year: 2022, quarter: 4,
        status: "accepted", submitted_at: Time.utc(2024, 1, 24, 2, 0, 0), confirmation_number: "MEF-2022Q4",
        source_fingerprint: "d" * 64)
      attrs = { tax_year: 2022, quarter: 4, lines: decrease, overreporting_recovery_kind: "paid_refund_or_credit",
                overpayment_paid_on: "2025-01-24", lookback_eligible_payment_total: "124.00" }
      expect { create_correction(process_type: "overreported_adjustment", original_filing_record_id: late_original.id, **attrs) }
        .to raise_error(described_class::ValidationError, /Only 46 days remain.*file an overreported Claim instead/)

      claim = create_correction(process_type: "overreported_claim", **attrs)
      claim = verify!(attach_late_original(claim, filed_on: "2024-01-24"))
      expect(claim).to have_attributes(three_year_expires_on: Date.new(2027, 1, 25), two_year_payment_expires_on: Date.new(2027, 1, 25),
        refund_statute_expires_on: Date.new(2027, 1, 25))
      statute = described_class.readiness(claim).fetch(:statute)
      expect(statute).to have_attributes(remaining_refund_days: 46, adjustment_blocked_90_day: true,
        governing_cap_basis: "section_6511b2_three_year_lookback", recoverable_cap: BigDecimal("124"), cap_exceeded: false)

      reviewed = service.review!(correction: claim, lock_version: claim.lock_version)
      ready = service.mark_ready!(correction: reviewed, lock_version: reviewed.lock_version)
      expect(ready.status).to eq("ready_to_file")
      expect(Form941xCorrection.ready_for_filing_amendment?(ready, filing_type: "federal_941", tax_year: 2022, quarter: 4,
        agency: "", amendment_track: "claim")).to be(true)

      bars = described_class.process_bars(reviewed, described_class.calculator_for(reviewed).call)
      expect(bars["overreported_adjustment"].join).to include("Only 46 days remain")
    end

    it "allows saving a 2022 Adjustment draft claiming section 6511(c) consent before attaching the consent file, then gates review" do
      original_2022 = PayrollFilingRecord.create!(company: company, filing_type: "federal_941", tax_year: 2022, quarter: 4,
        status: "accepted", submitted_at: Time.utc(2023, 1, 31, 2, 0, 0), confirmation_number: "MEF-2022Q4-CONSENT",
        source_fingerprint: "e" * 64)
      draft = create_correction(
        tax_year: 2022, quarter: 4, process_type: "overreported_adjustment", lines: decrease,
        overreporting_recovery_kind: "paid_refund_or_credit", overpayment_paid_on: "2023-01-31",
        original_filing_record_id: original_2022.id,
        has_statute_consent_agreement: true, consent_executed_on: "2025-12-01",
        consent_assessment_expires_on: "2028-04-15", consent_refund_expires_on: "2028-10-15",
        statute_extension_authority: "Signed Form SS-10 consent", statute_extension_recoverable_cap: "124.00"
      )
      expect(draft.status).to eq("draft")

      verified = verify!(draft)
      expect { service.review!(correction: verified, lock_version: verified.lock_version) }
        .to raise_error(described_class::ValidationError, /signed consent agreement file/)

      attached = service.attach_evidence!(correction: verified, field: "statute_extension",
        lock_version: verified.lock_version, client_document_id: proof_document.id)
      reviewed = service.review!(correction: attached, lock_version: attached.lock_version)
      ready = service.mark_ready!(correction: reviewed, lock_version: reviewed.lock_version)
      expect(ready.status).to eq("ready_to_file")
    end

    it "allows saving an external-original Adjustment draft before its original_filed_on is attached, then gates review" do
      draft = create_correction(
        tax_year: 2022, quarter: 4, process_type: "overreported_adjustment", lines: decrease,
        overreporting_recovery_kind: "paid_refund_or_credit", overpayment_paid_on: "2025-06-01",
        lookback_eligible_payment_total: "124.00"
      )
      expect(draft.status).to eq("draft")
      expect { service.review!(correction: draft, lock_version: draft.lock_version) }
        .to raise_error(described_class::ValidationError, /Record when the original Form 941 was filed/)

      attached = verify!(attach_late_original(draft, filed_on: "2025-06-01"))
      reviewed = service.review!(correction: attached, lock_version: attached.lock_version)
      ready = service.mark_ready!(correction: reviewed, lock_version: reviewed.lock_version)
      expect(ready.status).to eq("ready_to_file")
    end

    it "blocks review when the requested refund exceeds the lookback cap" do
      claim = create_correction(process_type: "overreported_claim", lines: decrease, overreporting_recovery_kind: "paid_refund_or_credit",
        overpayment_paid_on: "2026-10-15", lookback_eligible_payment_total: "100.00")
      claim = prepare_for_review(claim)

      expect { service.review!(correction: claim, lock_version: claim.lock_version) }
        .to raise_error(described_class::ValidationError, /\$124\.00, more than the \$100\.00 recoverable/)
    end

    it "routes an interest-free exclusion to CPA review and refuses ready to file" do
      correction = prepare_for_review(create_correction(discovery_date: "2026-11-20", expected_filing_date: "2026-12-15",
        underpayment_paid_on: "2026-12-10", underpayment_payment_reference: "EFTPS-0001", interest_free_exclusion_reason: "irs_examination"))
      expect(correction.manual_cpa_review_reasons.join).to include("Issue raised in an IRS examination of a prior return period")

      reviewed = service.review!(correction: correction, lock_version: correction.lock_version)
      expect { service.mark_ready!(correction: reviewed, lock_version: reviewed.lock_version) }
        .to raise_error(described_class::ValidationError, /Manual CPA review is required: .*Issue raised in an IRS examination of a prior return period/)

      cleared = service.update!(correction: reviewed.reload, attributes: { lock_version: reviewed.reload.lock_version,
        interest_free_exclusion_reason: "" })
      statute = described_class.readiness(cleared).fetch(:statute)
      expect(statute).to have_attributes(interest_free_eligible: true, timely_by_discovery_due_date: true)
      expect(cleared.manual_cpa_review_required).to be(false)
    end

    it "refuses impossible statute inputs" do
      correction = create_correction
      update = ->(attrs) { service.update!(correction: correction, attributes: attrs.merge(lock_version: correction.lock_version)) }

      expect { update.call(overpayment_paid_on: "2026-12-11") }.to raise_error(described_class::ValidationError, /cannot be in the future/)
      expect { update.call(expected_filing_date: "2026-13-01") }.to raise_error(described_class::ValidationError, /valid date/)
      expect { update.call(lookback_eligible_payment_total: "12.345") }.to raise_error(described_class::ValidationError, /dollar amount/)
      expect { update.call(lookback_eligible_payment_total: "-5.00") }.to raise_error(described_class::ValidationError, /negative/)
      expect { update.call(interest_free_exclusion_reason: "other") }.to raise_error(described_class::ValidationError, /exclusion/)
      expect { update.call(qualifying_postmark_proof: { proof_type: "fax" }) }.to raise_error(described_class::ValidationError, /proof type/)
      expect { update.call(consent_executed_on: "2026-12-01", consent_assessment_expires_on: "2026-11-01") }
        .to raise_error(described_class::ValidationError, /executed on or before/)

      saved = update.call(qualifying_postmark_proof: { relies_on_section_7502: "true", proof_type: "usps_postmark",
        postmark_date: "2026-12-09", carrier_or_channel: "USPS", tracking_or_receipt_reference: "PM-1", unknown: "dropped" })
      expect(saved.qualifying_postmark_proof).to eq("relies_on_section_7502" => true, "proof_type" => "usps_postmark",
        "postmark_date" => "2026-12-09", "carrier_or_channel" => "USPS", "tracking_or_receipt_reference" => "PM-1")
    end

    it "retains and audits statute extension proof atomically and refuses other companies' or archived files" do
      correction = create_correction
      document = proof_document
      linked = service.attach_evidence!(correction: correction, field: "statute_extension", lock_version: correction.lock_version,
        client_document_id: document.id, statute_extension_authority: "Signed consent to extend the assessment period")

      expect(linked).to have_attributes(statute_extension_document_id: document.id, has_statute_consent_agreement: true,
        statute_extension_authority: "Signed consent to extend the assessment period")
      expect(document.reload.evidence_retained).to be(true)
      log = AuditLog.find_by!(action: Form941xCorrection::EVIDENCE_AUDIT_ACTION, record_id: correction.id)
      expect(log.metadata).to include("field" => "statute_extension", "new_document_id" => document.id)
      expect(described_class.readiness(linked).fetch(:statute).blocking_reasons.join)
        .to include("Section 6511(c) consent agreement: add the date the consent was executed")

      other_company = create(:company, organization: organization)
      foreign = create(:client_document, company: other_company, uploaded_by: admin, category: "filing_evidence", scan_status: "clean")
      expect {
        service.attach_evidence!(correction: linked, field: "statute_extension", lock_version: linked.lock_version,
          client_document_id: foreign.id)
      }.to raise_error(described_class::NotFound)

      archived = proof_document
      archived.update_columns(archived_at: Time.current)
      expect {
        service.attach_evidence!(correction: linked, field: "statute_extension", lock_version: linked.lock_version,
          client_document_id: archived.id)
      }.to raise_error(described_class::ValidationError, /Archived files/)
      expect(linked.reload.statute_extension_document_id).to eq(document.id)
    end
  end

  describe "Schedule B modes, Part 2 certifications, and CAWR W-2c linkage (p1.08)" do
    it "decouples schedule_b_mode from payment timing and distinguishes Schedule B-caused vs unrelated FTD penalties" do
      # Hold timely filing (discovery 2026-11-20 -> due 2027-02-01) and unpaid/late payment constant.
      unrelated = prepare_for_review(create_correction(
        discovery_date: "2026-11-20",
        expected_filing_date: "2026-12-10",
        underpayment_paid_on: nil, # unpaid -> NOT interest-free, but still timely filed!
        amended_schedule_b: {
          "depositor_schedule" => "semiweekly",
          "has_assessed_ftd_penalty" => true,
          "ftd_penalty_caused_by_schedule_b_error" => false
        }
      ))
      expect(unrelated.schedule_b_mode).to eq("omitted_timely_increase")
      expect(unrelated.manual_cpa_review_required).to be(false)
      reviewed = service.review!(correction: unrelated, lock_version: unrelated.lock_version)
      ready = service.mark_ready!(correction: reviewed, lock_version: reviewed.lock_version)
      expect(ready.status).to eq("ready_to_file")

      # Toggle ONLY ftd_penalty_caused_by_schedule_b_error => true, keeping payment unpaid -> routes to manual_cpa_schedule_b
      caused = service.update!(correction: ready, attributes: {
        lock_version: ready.lock_version,
        amended_schedule_b: {
          "depositor_schedule" => "semiweekly",
          "has_assessed_ftd_penalty" => true,
          "ftd_penalty_caused_by_schedule_b_error" => true
        }
      })
      expect(caused.status).to eq("draft")
      expect(caused.schedule_b_mode).to eq("manual_cpa_schedule_b")
      expect(caused.manual_cpa_review_required).to be(true)
      expect(caused.inputs_fingerprint).not_to eq(ready.inputs_fingerprint)

      reviewed_caused = service.review!(correction: caused, lock_version: caused.lock_version)
      expect { service.mark_ready!(correction: reviewed_caused, lock_version: reviewed_caused.lock_version) }
        .to raise_error(described_class::ValidationError, /Manual CPA review is required:.*Schedule B/)
    end

    it "refuses review on a 1-cent mismatch in reconciled_amended_schedule_b and passes when reconciled penny-for-penny" do
      # Discovery 2026-09-15 -> Q3 due date 2026-11-02 -> late on 2026-12-10
      correction = prepare_for_review(create_correction(
        discovery_date: "2026-09-15",
        amended_schedule_b: {
          "depositor_schedule" => "semiweekly",
          "original_line_12_total_tax" => "10000.00",
          "daily_liabilities" => {
            "month_1" => { "15" => "3374.67" },
            "month_2" => { "15" => "3374.67" },
            "month_3" => { "15" => "3374.65" } # $0.01 short of $10,124.00
          }
        }
      ))
      expect(correction.schedule_b_mode).to eq("reconciled_amended_schedule_b")
      expect { service.review!(correction: correction, lock_version: correction.lock_version) }
        .to raise_error(described_class::ValidationError, /penny-for-penny.*-\$0\.01/)

      fixed = service.update!(correction: correction, attributes: {
        lock_version: correction.lock_version,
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
      reviewed = service.review!(correction: fixed, lock_version: fixed.lock_version)
      expect(service.mark_ready!(correction: reviewed, lock_version: reviewed.lock_version).status).to eq("ready_to_file")
    end

    it "validates linked W-2c batch ownership, year, non-void status, and FICA discrepancy explanation" do
      other_company = create(:company, organization: organization)
      other_batch = W2cCorrectionBatch.create!(company: other_company, tax_year: 2026, sequence_number: 1,
        target_agencies: %w[ssa drt], reason_summary: "Other company")
      voided_batch = W2cCorrectionBatch.create!(company: company, tax_year: 2026, sequence_number: 1, status: "voided",
        target_agencies: %w[ssa drt], reason_summary: "Voided")
      active_batch = W2cCorrectionBatch.create!(company: company, tax_year: 2026, sequence_number: 2,
        target_agencies: %w[ssa drt], reason_summary: "Q3 wages")
      employee = create(:employee, company: company)
      W2cCorrectionItem.create!(
        company: company, w2c_correction_batch: active_batch, employee: employee, before_ssn: "123456789",
        before_values: W2c::Fields.empty_values.merge("first_name" => "Ana", "last_name" => "Reyes", "social_security_wages" => "10000.00", "social_security_tax_withheld" => "620.00"),
        after_values: W2c::Fields.empty_values.merge("first_name" => "Ana", "last_name" => "Reyes", "social_security_wages" => "10500.00", "social_security_tax_withheld" => "651.00")
      )

      expect { create_correction(linked_w2c_batch_id: other_batch.id) }
        .to raise_error(described_class::ValidationError, /eligible non-void SSA W-2c correction batch/)
      expect { create_correction(linked_w2c_batch_id: voided_batch.id) }
        .to raise_error(described_class::ValidationError, /voided W-2c correction batch cannot be linked/)

      # Linked active batch with $500 discrepancy vs $1,000 Form 941-X blocks review until explained
      linked = prepare_for_review(create_correction(
        linked_w2c_batch_id: active_batch.id,
        cawr_w2_certification: { "line_3_certified" => true }
      ))
      expect { service.review!(correction: linked, lock_version: linked.lock_version) }
        .to raise_error(described_class::ValidationError, /discrepancy explanation/)

      explained = service.update!(correction: linked, attributes: {
        lock_version: linked.lock_version,
        cawr_w2_certification: {
          "line_3_certified" => true,
          "discrepancy_explanation" => "Second W-2c batch will cover remaining $500 employee wage correction."
        }
      })
      expect(explained.cawr_w2_certification["reviewed_discrepancy_snapshot"]).to include(
        "social_security_wages" => { "form_941x_delta" => "1000.00", "w2c_delta" => "500.00", "difference" => "500.00" }
      )
      reviewed = service.review!(correction: explained, lock_version: explained.lock_version)
      expect(reviewed.status).to eq("reviewed")

      # Editing the linked W-2c batch invalidates both readiness (snapshot drift) and inputs_fingerprint!
      item = active_batch.items.first
      item.update!(
        after_values: item.after_values.merge("social_security_wages" => "10200.00", "social_security_tax_withheld" => "632.40")
      )
      expect(reviewed.reload.compute_inputs_fingerprint).not_to eq(reviewed.inputs_fingerprint)
      expect { service.mark_ready!(correction: reviewed, lock_version: reviewed.lock_version) }
        .to raise_error(described_class::ValidationError, /changed after the discrepancy explanation was recorded/)

      # Re-confirming updated discrepancies clears the blocker and refreshes the snapshot
      reconfirmed = service.update!(correction: reviewed, attributes: {
        lock_version: reviewed.lock_version,
        cawr_w2_certification: {
          "line_3_certified" => true,
          "discrepancy_explanation" => "Reviewed updated $800 W-2c discrepancy."
        }
      })
      expect(reconfirmed.cawr_w2_certification.dig("reviewed_discrepancy_snapshot", "social_security_wages", "difference")).to eq("800.00")
      re_reviewed = service.review!(correction: reconfirmed, lock_version: reconfirmed.lock_version)
      expect(service.mark_ready!(correction: re_reviewed, lock_version: re_reviewed.lock_version).status).to eq("ready_to_file")
    end

    it "evaluates filed corrections as of their bound filing date and supports audited reopen_after_rejection" do
      original = accepted_original
      correction = verify!(create_correction(
        original_filing_record_id: original.id,
        discovery_date: "2026-11-20",
        amended_schedule_b: { "depositor_schedule" => "semiweekly" }
      ))
      reviewed = service.review!(correction: correction, lock_version: correction.lock_version)
      ready = service.mark_ready!(correction: reviewed, lock_version: reviewed.lock_version)

      amendment = PayrollFilingRecord.create!(
        company: company, filing_type: "federal_941", filing_kind: "amendment", amendment_track: "adjustment",
        tax_year: 2026, quarter: 3, sequence_number: 1, status: "submitted",
        submitted_at: Time.utc(2026, 12, 10, 2, 0, 0), confirmation_number: "MEF-941X-1",
        source_fingerprint: "d" * 64, supersedes_filing_record: original, effective_baseline_filing_record: original, lineage_preserved: true
      )
      ready.update_columns(status: "filed", amendment_filing_record_id: amendment.id)

      # Non-rejected filed correction cannot be reopened
      expect { service.reopen_after_rejection!(correction: ready.reload, lock_version: ready.lock_version) }
        .to raise_error(described_class::ValidationError, /rejected amendment filing/)

      # Weeks later (past discovery due date 2027-02-01), filed correction still evaluates as of 2026-12-10
      travel_back
      travel_to(Time.utc(2027, 2, 10, 2, 0, 0))
      filed_readiness = described_class.readiness(ready.reload)
      expect(filed_readiness[:statute].effective_filing_date).to eq(Date.new(2026, 12, 10))
      expect(filed_readiness[:statute].filing_date_basis).to eq("actual_filing_date")
      expect(filed_readiness[:schedule_b].mode).to eq("omitted_timely_increase")

      # Mark filing record rejected -> reopen_after_rejection transitions back to draft, preserves link & hold, audits
      amendment.update!(status: "rejected", resolved_at: Time.current)
      reopened = service.reopen_after_rejection!(correction: ready.reload, lock_version: ready.lock_version)
      expect(reopened).to have_attributes(
        status: "draft",
        amendment_filing_record_id: amendment.id,
        irs_disposition: "pending",
        reviewed_by_id: nil,
        reviewed_at: nil,
        inputs_fingerprint: nil,
        schedule_b_mode: "reconciled_amended_schedule_b"
      )
      expect(reopened.editable?).to be(true)
      expect(reopened.locally_voidable?).to be(false)

      log = AuditLog.find_by!(action: "form_941x_corrections#reopen_after_rejection", record_id: reopened.id)
      expect(log.metadata).to include("rejected_amendment_filing_record_id" => amendment.id)

      # Process type still cannot change once submitted
      expect {
        service.update!(correction: reopened, attributes: {
          lock_version: reopened.lock_version,
          process_type: "overreported_adjustment"
        })
      }.to raise_error(described_class::ValidationError, /Process type cannot be changed/)
    end
  end
end
