# frozen_string_literal: true

require "rails_helper"
require "pdf/reader"

RSpec.describe Form941xWorksheetPdfGenerator do
  include ActiveSupport::Testing::TimeHelpers
  include PdfBoxText

  let!(:organization) { create(:organization, status: "active") }
  let!(:company) { create(:company, organization: organization, name: "Harbor Supply Co", ein: "66-1234567") }
  let!(:admin) { create(:user, role: :org_admin, organization: organization, company: company) }
  let(:service) { Form941x::CorrectionService.new(actor: admin) }

  around { |example| travel_to(Time.utc(2026, 12, 10, 2, 0, 0)) { example.run } }

  before { ModuleSwitch.turn_on!(company, Form941xCorrection::SWITCH_KEY, actor: admin, expected_id: nil) }

  def pdf_text(bytes)
    PDF::Reader.new(StringIO.new(bytes)).pages.flat_map { |page| pdf_rows(page) }.join("\n")
  end

  def create_sample_correction(target_company: company, status: "draft", amended_schedule_b: nil, **attrs)
    unless ModuleSwitch.on?(target_company, Form941xCorrection::SWITCH_KEY)
      actor = target_company == company ? admin : create(:user, role: :org_admin, organization: target_company.organization, company: target_company)
      ModuleSwitch.turn_on!(target_company, Form941xCorrection::SWITCH_KEY, actor: actor, expected_id: nil)
    end
    correction = service.create!(
      company: target_company,
      attributes: {
        tax_year: 2026,
        quarter: 3,
        process_type: "underreported",
        discovery_date: "2026-11-20",
        part4_explanation: "Omitted quarterly bonus wages for staff member.",
        amended_schedule_b: amended_schedule_b || { "depositor_schedule" => "monthly" },
        cawr_w2_certification: {
          "line_3_certified" => true,
          "w2_status" => "w2_not_yet_filed",
          "w2c_required" => false,
          "explanation" => "Current-year 2026 Forms W-2 have not yet been filed."
        },
        line_values: {
          "line_8_ss_wages" => { "corrected" => "11000.00", "previously_reported" => "10000.00" }
        }
      }.merge(attrs)
    )
    if status != "draft"
      correction.update_columns(status: status, baseline_verified_at: Time.current, baseline_verified_by_id: admin.id)
    end
    correction.reload
  end

  it "renders Guam-adjusted worksheet sections, omits Lines 6-7 note, redacts SSN-shaped text, and marks drafts DRAFT" do
    correction = create_sample_correction(
      part4_explanation: "Bonus wages omitted; accidental digits 123-45-6789 must be redacted."
    )
    generator = described_class.new(correction: correction)
    text = pdf_text(generator.generate)

    expect(text).to include(
      "Form 941-X Worksheet (Guam-Adjusted)",
      "Worksheet — For Review & Filing Preparation (Not an IRS Substitute Form)",
      "Harbor Supply Co",
      "66-1234567",
      "Q3 2026",
      "Guam-adjusted: Form 941-X Lines 6–7",
      "Line 8: Taxable social security wages",
      "$11,000.00",
      "$10,000.00",
      "+$1,000.00",
      "+$124.00",
      "Not applicable (monthly depositor)",
      "[REDACTED]",
      "DRAFT"
    )
    expect(text).not_to include("123-45-6789")
    expect(generator).to be_draft
    expect(generator.filename).to eq("form_941x_worksheet_Harbor_Supply_Co_2026_q3_1.pdf")
  end

  it "renders the full reconciled Amended Schedule B daily liability table when mode is reconciled_amended_schedule_b" do
    original = PayrollFilingRecord.create!(
      company: company, filing_type: "federal_941", tax_year: 2026, quarter: 3,
      status: "accepted", submitted_at: Time.utc(2026, 10, 30, 2, 0, 0),
      confirmation_number: "MEF-PDF-Q3", source_fingerprint: "a" * 64
    )
    correction = create_sample_correction(
      original_filing_record_id: original.id,
      discovery_date: "2026-09-15", # Q3 discovery -> due date 2026-11-02 -> late on 2026-12-10
      amended_schedule_b: {
        "depositor_schedule" => "semiweekly",
        "original_line_12_total_tax" => "10000.00",
        "daily_liabilities" => {
          "month_1" => { "15" => "3374.67" },
          "month_2" => { "15" => "3374.67" },
          "month_3" => { "15" => "3374.66" }
        }
      }
    )
    verified = service.verify_baseline!(
      correction: correction,
      lock_version: correction.lock_version,
      expected_baseline_fingerprint: Form941x::CorrectionService.baseline_fingerprint(correction)
    )
    reviewed = service.review!(correction: verified, lock_version: verified.lock_version)
    ready = service.mark_ready!(correction: reviewed, lock_version: reviewed.lock_version)

    generator = described_class.new(correction: ready)
    text = pdf_text(generator.generate)

    expect(text).to include(
      "Reconciled Amended Schedule B",
      "Month 1 (July)",
      "Month 2 (August)",
      "Month 3 (September)",
      "$3,374.67",
      "$3,374.66",
      "$10,124.00",
      "Reconciled ($0.00 variance)",
      "(current ChST date)"
    )
    expect(text).not_to include("current chst date")
    expect(text).not_to include("DRAFT")
    expect(generator).not_to be_draft
  end

  it "keeps DRAFT watermark on stale ready_to_file corrections with live blockers and preserves filing-date Schedule B disposition on filed corrections" do
    original = PayrollFilingRecord.create!(
      company: company, filing_type: "federal_941", tax_year: 2026, quarter: 3,
      status: "accepted", submitted_at: Time.utc(2026, 10, 30, 2, 0, 0),
      confirmation_number: "MEF-PDF-TIMELY", source_fingerprint: "b" * 64
    )
    # Timely semiweekly increase (discovery 2026-11-20 -> due 2027-02-01)
    correction = create_sample_correction(
      original_filing_record_id: original.id,
      discovery_date: "2026-11-20",
      amended_schedule_b: { "depositor_schedule" => "semiweekly" }
    )
    verified = service.verify_baseline!(
      correction: correction,
      lock_version: correction.lock_version,
      expected_baseline_fingerprint: Form941x::CorrectionService.baseline_fingerprint(correction)
    )
    reviewed = service.review!(correction: verified, lock_version: verified.lock_version)
    ready = service.mark_ready!(correction: reviewed, lock_version: reviewed.lock_version)

    # Advance past discovery due date (2027-02-01): unfiled ready_to_file now has live Schedule B blocker -> keeps DRAFT!
    travel_back
    travel_to(Time.utc(2027, 2, 10, 2, 0, 0))
    stale_generator = described_class.new(correction: ready.reload)
    expect(stale_generator).to be_draft
    expect(pdf_text(stale_generator.generate)).to include("DRAFT")

    # Once bound to a timely 2026-12-10 filing record and marked filed, PDF evaluates as of filing date!
    amendment = PayrollFilingRecord.create!(
      company: company, filing_type: "federal_941", filing_kind: "amendment", amendment_track: "adjustment",
      tax_year: 2026, quarter: 3, sequence_number: 1, status: "submitted",
      submitted_at: Time.utc(2026, 12, 10, 2, 0, 0), confirmation_number: "MEF-941X-FILED",
      source_fingerprint: "c" * 64, supersedes_filing_record: original, effective_baseline_filing_record: original, lineage_preserved: true
    )
    ready.update_columns(status: "filed", amendment_filing_record_id: amendment.id)

    filed_generator = described_class.new(correction: ready.reload)
    filed_text = pdf_text(filed_generator.generate)
    expect(filed_generator).not_to be_draft
    expect(filed_text).not_to include("DRAFT")
    expect(filed_text).to include("Omitted — timely underreported increase", "2026-12-10")
  end

  it "renders a 4,500-character multi-paragraph Part 4 explanation cleanly across pages without CannotFit" do
    long_paragraphs = (1..18).map do |idx|
      "Paragraph #{idx}: " + ("Detailed Form 941-X correction explanation covering quarterly payroll adjustments. " * 3)
    end.join("\n\n")
    expect(long_paragraphs.length).to be >= 4_500
    expect(long_paragraphs.length).to be <= 5_000

    correction = create_sample_correction(part4_explanation: long_paragraphs)
    generator = described_class.new(correction: correction)
    bytes = generator.generate
    reader = PDF::Reader.new(StringIO.new(bytes))
    text = pdf_text(bytes)

    expect(reader.page_count).to be >= 2
    expect(text).to include("Paragraph 1:", "Paragraph 18:")
  end

  it "renders linked W-2c summary, Part 4 / Line 43 protective Claim details only when active, and DEMO watermark/footer for demo companies" do
    demo = create(:company, organization: organization, name: "Demo Harbor Co", ein: "66-7654321",
      payroll_environment: "live", demo: true,
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "f941x-pdf-demo" })
    batch = W2cCorrectionBatch.create!(company: demo, tax_year: 2026, sequence_number: 1, target_agencies: %w[ssa drt],
      reason_summary: "Adjusted FICA wages")
    correction = create_sample_correction(
      target_company: demo,
      status: "filed",
      process_type: "overreported_claim",
      overreporting_recovery_kind: "paid_refund_or_credit",
      overpayment_paid_on: "2026-10-15",
      lookback_eligible_payment_total: "200.00",
      linked_w2c_batch_id: batch.id,
      part2_certifications: {
        "near_expiration_protective_claim" => true,
        "line_43_protective_claim_explanation" => "Protective Claim filed pending employee written consents."
      },
      cawr_w2_certification: {
        "line_3_certified" => true,
        "discrepancy_explanation" => "W-2c batch pending final employee items."
      },
      line_values: {
        "line_8_ss_wages" => { "corrected" => "9000.00", "previously_reported" => "10000.00" }
      }
    )
    generator = described_class.new(correction: correction)
    text = pdf_text(generator.generate)

    expect(text).to include(
      "DEMO",
      "[DEMO]",
      DemoPdfFooter::TEXT,
      "Near-expiration protective Claim",
      "Part 4 / Line 43 — Near-Expiration Protective Claim Explanation",
      "Protective Claim filed pending employee written consents.",
      "W-2c batch 2026-1"
    )
    expect(text).not_to include("DRAFT")

    # When near_expiration_protective_claim is inactive, Line 43 explanation is NOT printed even if stale text existed
    correction.update_columns(part2_certifications: {
      "line_5b_employee_consent_obtained" => true,
      "line_43_protective_claim_explanation" => "Should never print when protective claim is off."
    })
    inactive_text = pdf_text(described_class.new(correction: correction.reload).generate)
    expect(inactive_text).not_to include("Should never print when protective claim is off.")
    expect(inactive_text).not_to include("Part 4 / Line 43 — Near-Expiration Protective Claim Explanation")
  end
end
