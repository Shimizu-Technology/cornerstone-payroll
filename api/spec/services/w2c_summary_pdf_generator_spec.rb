# frozen_string_literal: true

require "rails_helper"
require "pdf/reader"

RSpec.describe W2cSummaryPdfGenerator do
  include ActiveSupport::Testing::TimeHelpers
  include PdfBoxText

  let(:company) { create(:company, name: "Harbor Supply Co", ein: "66-1234567") }
  let(:admin) { create(:user, role: :org_admin, organization: company.organization, company: company) }

  around { |example| travel_to(Time.utc(2026, 12, 10, 2, 0, 0)) { example.run } }

  def batch_with_items(status: "draft", target_company: company)
    employee = create(:employee, company: target_company, first_name: "Ana", last_name: "Reyes")
    other_employee = create(:employee, company: target_company, first_name: "Ben", last_name: "Cruz")
    batch = W2cCorrectionBatch.create!(company: target_company, tax_year: 2025, sequence_number: 1, target_agencies: %w[ssa drt],
      reason_summary: "Box 3 understated", ssa_external_original_reference: w2c_external_reference)
    W2cCorrectionItem.create!(company: target_company, w2c_correction_batch: batch, employee: employee, before_ssn: "123456789", after_ssn: "987654321",
      before_values: w2c_values, after_values: w2c_values("social_security_wages" => "51250.50", "box12" => { "D" => "1000.00", "W" => "300.00" }))
    W2cCorrectionItem.create!(company: target_company, w2c_correction_batch: batch, employee: other_employee, before_ssn: "111223333",
      before_values: w2c_values("first_name" => "Ben", "last_name" => "Cruz"),
      after_values: w2c_values("first_name" => "Ben", "last_name" => "Cruz", "guam_income_tax_withheld" => "3900.00"))
    unless status == "draft"
      batch.update_columns(status: status, baseline_verified_at: Time.current, baseline_verified_by_id: admin.id, reviewed_at: Time.current,
        reviewed_by_id: admin.id, ssa_original_complete_verified: true, inputs_fingerprint: "c" * 64)
    end
    batch.reload
  end

  def pdf_text(bytes)
    PDF::Reader.new(StringIO.new(bytes)).pages.flat_map { |page| pdf_rows(page) }.join("\n")
  end

  it "prints masked SSNs only, Before / Correct / Difference rows, and company W-3c totals with a DRAFT mark" do
    generator = described_class.new(batch: batch_with_items)
    text = pdf_text(generator.generate)

    expect(text).to include("Form W-2c / W-3c Correction Summary", "Harbor Supply Co", "XXX-XX-6789", "XXX-XX-4321", "XXX-XX-3333")
    expect(text).not_to include("123456789", "123-45-6789", "987654321", "111223333")
    expect(text).to include("Company W-3c totals", "Employees corrected: 2")
    expect(text).to include("$50,000.00", "$51,250.50", "+$1,250.50")
    expect(text).to include("Box 12 code D", "-$500.00", "Box 12 code W", "+$300.00")
    expect(text).to include("Box 2 Guam income tax withheld", "-$100.00")
    expect(text).to include("DRAFT")
    expect(text).not_to include(DemoPdfFooter::TEXT)
    expect(generator).to be_draft
    expect(generator.filename).to eq("w2c_summary_Harbor_Supply_Co_2025_1.pdf")
  end

  it "never prints nine digits typed into free text, because the model and database refuse them first" do
    batch = batch_with_items
    item = batch.items.first
    text = "SSN was 123456789"
    expect(batch.update(reason_summary: text)).to be(false)
    expect(item.update(correction_reason: text)).to be(false)
    expect(batch.update(drt_external_original_reference: w2c_external_reference("confirmation_number" => text))).to be(false)
    expect do
      W2cCorrectionBatch.transaction(requires_new: true) { batch.reload.update_column(:reason_summary, text) }
    end.to raise_error(ActiveRecord::StatementInvalid, /w2c_batches_no_ssn_text_check/)
    expect do
      W2cCorrectionItem.transaction(requires_new: true) { item.reload.update_column(:correction_reason, text) }
    end.to raise_error(ActiveRecord::StatementInvalid, /w2c_items_values_no_ssn_text_check/)

    pdf = pdf_text(described_class.new(batch: batch.reload).generate)
    expect(pdf).to include("Box 3 understated")
    expect(pdf).not_to include("123456789")
  end

  it "prints a money-shaped nine-digit Box 3 amount but refuses it in confirmation numbers, names, suffixes, and reasons" do
    batch = batch_with_items
    item = batch.items.first
    money = "123456789.00"
    expect(batch.update(drt_external_original_reference: w2c_external_reference("confirmation_number" => money))).to be(false)
    expect(batch.reload.update(reason_summary: money)).to be(false)
    batch.reload
    expect(item.update(correction_reason: money)).to be(false)
    %w[first_name last_name suffix].each do |field|
      expect(item.reload.update(after_values: item.canonical_after.merge(field => money))).to be(false), field
    end
    expect do
      W2cCorrectionBatch.transaction(requires_new: true) do
        batch.update_column(:ssa_external_original_reference, w2c_external_reference("confirmation_number" => money))
      end
    end.to raise_error(ActiveRecord::StatementInvalid, /w2c_batches_no_ssn_text_check/)

    expect(item.reload.update(after_values: item.canonical_after.merge("social_security_wages" => money))).to be(true)
    pdf = pdf_text(described_class.new(batch: batch.reload).generate)
    expect(pdf).to include("123,456,789.00")
    expect(pdf).not_to include("confirmation 123456789", "123456789.00")
  end

  it "redacts an SSN-shaped confirmation number on a linked in-app original" do
    batch = batch_with_items
    original = w2c_original_record(company, agency: "drt", confirmation: "123-45-6789")
    batch.update!(drt_original_filing_record: original)

    pdf = pdf_text(described_class.new(batch: batch.reload).generate)
    expect(pdf).to include("In-app filing, confirmation [REDACTED]")
    expect(pdf).not_to include("123-45-6789", "45-6789")
  end

  it "totals W-3c boxes only from items whose box changed, in W3cTotals and the PDF" do
    ana = create(:employee, company: company, first_name: "Ana", last_name: "Reyes")
    ben = create(:employee, company: company, first_name: "Ben", last_name: "Cruz")
    batch = W2cCorrectionBatch.create!(company: company, tax_year: 2025, sequence_number: 1, target_agencies: %w[ssa], reason_summary: "Wages and name")
    W2cCorrectionItem.create!(company: company, w2c_correction_batch: batch, employee: ana, before_ssn: "123456789",
      before_values: w2c_values, after_values: w2c_values("social_security_wages" => "51000.00"))
    W2cCorrectionItem.create!(company: company, w2c_correction_batch: batch, employee: ben, before_ssn: "111223333",
      before_values: w2c_values("first_name" => "Ben", "last_name" => "Cruz", "social_security_wages" => "40000.00"),
      after_values: w2c_values("first_name" => "Ben", "last_name" => "Cruz-Lee", "social_security_wages" => "40000.00"))

    totals = W2c::W3cTotals.call(batch.reload.items.to_a)
    expect(totals[:boxes]["social_security_wages"]).to eq(before: "50000.00", after: "51000.00", difference: "1000.00")
    expect(totals[:boxes]["wages_tips_other_comp"]).to eq(before: "0.00", after: "0.00", difference: "0.00")

    rows = PDF::Reader.new(StringIO.new(described_class.new(batch: batch).generate)).pages.flat_map { |page| pdf_rows(page) }
    w3c_row = rows.find { |row| row.include?("Box 3 Social security wages") }
    expect(w3c_row).to include("$50,000.00", "$51,000.00", "+$1,000.00")
    expect(rows.join("\n")).not_to include("$90,000.00", "$91,000.00", "$100,000.00")
  end

  it "drops the DRAFT mark once ready to file and marks demo companies DEMO with the demo footer" do
    ready_text = pdf_text(described_class.new(batch: batch_with_items(status: "ready_to_file")).generate)
    expect(ready_text).not_to include("DRAFT")

    demo = create(:company, organization: company.organization, name: "Demo Harbor", payroll_environment: "live", demo: true,
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "w2c-pdf-demo" })
    demo_text = pdf_text(described_class.new(batch: batch_with_items(status: "filed", target_company: demo)).generate)
    expect(demo_text).to include("DEMO", DemoPdfFooter::TEXT, "[DEMO]")
    expect(demo_text).not_to include("DRAFT")
  end
end
