# frozen_string_literal: true

require "rails_helper"

RSpec.describe PayrollSubmissions::CreateRevision do
  let(:company) { create(:company, payroll_intake_source_types: [ "mosa_revel" ]) }
  let(:client) { create(:user, company: company, role: "client").tap { |user| CompanyAssignment.create!(user: user, company: company) } }
  let!(:run) { create(:pay_period, company: company, start_date: Date.new(2026, 10, 19), end_date: Date.new(2026, 11, 1), pay_date: Date.new(2026, 11, 5)) }
  let(:catalog) { PayrollSubmissions::Catalog.new(company: company, today: Date.new(2026, 11, 14)) }

  def send_revision(**params)
    described_class.new(company: company, actor: client, catalog: catalog,
      entry: catalog.resolve("2026-10-19_2026-11-01"), params: params).call
  end

  it "requires a structured change or no-changes answer even with a workbook" do
    expect do
      send_revision(revel_payroll: synthetic_pdf, workbook_choice: "attach", changes_workbook: synthetic_workbook)
    end.to raise_error(PayrollSubmissions::FileSet::Invalid) { |error| expect(error.details).to have_key("changes") }
    expect(PayrollSubmission.count).to eq(0)
  end

  [ nil, false, "false" ].each do |supporting|
    it "refuses new Excel with a kept workbook when supporting is #{supporting.inspect}" do
      first = send_revision(revel_payroll: synthetic_pdf, workbook_choice: "attach", changes_workbook: synthetic_workbook, no_changes: true).submission
      expect do
        send_revision(workbook_choice: "attach", no_changes: true, based_on_revision: 1,
          keep_document_ids: first.submission_documents.pluck(:client_document_id),
          attachments: [ synthetic_workbook("corrected.xlsx") ], excel_attachments_supporting: supporting)
      end.to raise_error(PayrollSubmissions::FileSet::Invalid) { |error| expect(error.details).to have_key("attachment") }
      expect(first.period.submissions.count).to eq(1)
    end
  end

  it "keeps explicitly confirmed supporting Excel separate from the imported workbook" do
    first = send_revision(revel_payroll: synthetic_pdf, workbook_choice: "attach", changes_workbook: synthetic_workbook, no_changes: true).submission
    result = send_revision(workbook_choice: "attach", no_changes: true, based_on_revision: 1,
      keep_document_ids: first.submission_documents.pluck(:client_document_id),
      attachments: [ synthetic_workbook("support.xlsx") ], excel_attachments_supporting: "true")
    expect(result.submission.revision).to eq(2)
    expect(result.submission.submission_documents.find_by!(role: "changes_workbook").client_document_id).to eq(first.submission_documents.find_by!(role: "changes_workbook").client_document_id)
    expect(result.submission.submission_documents.find_by!(role: "attachment").file_name_snapshot).to eq("support.xlsx")
  end
  it "relinks a legacy paid period from a voided run to its open replacement before submitting" do
    first = send_revision(revel_payroll: synthetic_pdf, workbook_choice: "none", no_changes: true).submission
    first.period.update!(status: "paid")
    run.update_columns(correction_status: "voided")
    replacement = create(:pay_period, company: company, start_date: run.start_date, end_date: run.end_date, pay_date: run.pay_date)
    fresh_catalog = PayrollSubmissions::Catalog.new(company: company, today: Date.new(2026, 11, 14))

    result = described_class.new(company: company, actor: client, catalog: fresh_catalog,
      entry: fresh_catalog.resolve("2026-10-19_2026-11-01"), params: {
        revel_payroll: synthetic_pdf, workbook_choice: "none", no_changes: true,
        notes: "Correction for replacement run", based_on_revision: first.revision
      }).call

    expect(result.submission.revision).to eq(2)
    expect(first.period.reload).to have_attributes(status: "submitted", pay_period_id: replacement.id)
    expect(first.period.status_events.last).to have_attributes(event: "submit", from_status: "paid", to_status: "submitted")
    expect(run.reload.correction_status).to eq("voided")
  end

  it "allows source correction after a legacy paid marker until the live run is finalized" do
    first = send_revision(revel_payroll: synthetic_pdf, workbook_choice: "none", no_changes: true).submission
    first.period.update!(status: "paid")
    second = send_revision(revel_payroll: synthetic_pdf, workbook_choice: "none", no_changes: true,
      notes: "Correction before commit", based_on_revision: first.revision).submission
    expect(second.revision).to eq(2)
    expect(second.period.reload.status).to eq("submitted")
    run.update_columns(status: "committed", committed_at: Time.current)
    expect do
      send_revision(revel_payroll: synthetic_pdf, workbook_choice: "none", no_changes: true,
        notes: "Correction after commit", based_on_revision: second.revision)
    end.to raise_error(PayrollSubmissionPeriod::TransitionError, /paid/)
  end
end
