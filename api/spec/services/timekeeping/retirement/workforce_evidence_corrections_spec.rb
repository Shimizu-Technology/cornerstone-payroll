# frozen_string_literal: true

require "rails_helper"

# p5.01 (#897): a mixed finalized batch pays its ordinary lines through
# allocations and acknowledgements and settles its correction line through a
# verified accounting correction (TimeTracking::CorrectionCoverage). The
# restore accepts each kind of line by its own evidence, and fails closed
# when a correction's disposition or receipt no longer proves the frozen line.
RSpec.describe "Retained workforce evidence with accounting corrections (p5.01)", :check_write_guard do
  include_context "exact source correction fixtures"
  include WorkforceEvidenceHelpers

  let(:next_import) { make_import(next_period, -1, "correction", "NEXT", mixed: true) }
  let(:owner) { create(:user, role: :org_admin, organization: company.organization, company: company, clerk_id: "user_p501x_owner") }
  let(:restorer) { Timekeeping::Retirement::WorkforceEvidenceRestorer.new(company: company) }
  let(:apply_mixed_batch) { true }

  # The original batch was applied (its acknowledgements recorded), the
  # correction confirmed, and the mixed batch applied: two ordinary lines
  # allocated and acknowledged, one line settled by the accounting correction.
  let!(:snapshot) do
    AirePayrollAcknowledgement.record!(time_tracking_import: original_import, status: "imported", occurred_at: Time.current)
    AirePayrollEntryAcknowledgement.record_for_import!(time_tracking_import: original_import, status: "imported", occurred_at: Time.current)
    confirm
    if apply_mixed_batch
      applied = TimeTracking::ApplyImportService.new(import: next_import, mappings: [], applied_by: actor).call
      expect(applied[:errors]).to eq([])
      expect(TimeTracking::CorrectionCoverage.new(next_import).verify_complete!).to be(true)
    end

    # The retained AIRE snapshot this company restores. A company has one
    # active source, so the correction's source steps aside while an AIRE
    # source opens the import gate, then everything is put back.
    source.update_columns(active: false)
    aire = create(:time_tracking_source, company: company, source_type: "aire_services", name: "AIRE")
    allow(DemoOutbound).to receive(:allowed?).and_return(true)
    retained_workforce_evidence!(company: company, owner: owner, employee: employee, pay_period: original_period).tap do
      aire.update_columns(active: false)
      source.update_columns(active: true)
    end
  end

  def disposition
    TimeTrackingCorrectionDisposition.find_by!(time_tracking_import: next_import)
  end

  def receipts
    restorer.restore(snapshot_id: snapshot.id).dig("sections", "receipts")
  end

  def tamper!(&)
    TenantScope.with_company(company.id) do
      ActiveRecord::Base.transaction do
        ActiveRecord::Base.connection.execute("SET LOCAL session_replication_role = replica")
        yield
      end
    end
  end

  it "passes a mixed batch: ordinary lines by allocation and acknowledgement, the correction by its verified disposition and receipt" do
    report = restorer.restore(snapshot_id: snapshot.id)
    expect(report.dig("sections", "receipts")).to include(
      "payable_lines_expected" => 4, "payable_lines_corrected" => 1, "payable_lines_unallocated" => 0, "payable_lines_unreconciled" => 0,
      "correction_dispositions" => 1, "correction_dispositions_unverified" => 0, "correction_receipts_missing" => 0,
      "correction_receipts_unverified" => 0, "correction_lines_unreconciled" => 0, "entry_acknowledgements_missing" => 0,
      "batch_acknowledgements_missing" => 0, "intact" => true
    )
    expect(report).to include("intact" => true), report["failed_sections"].inspect
  end

  it "fails when the correction's receipt no longer proves its hours" do
    receipt = disposition.time_tracking_correction_receipt
    tamper! { receipt.update_columns(payload: receipt.payload.merge("total_hours" => "-2.0", "regular_hours" => "-2.0")) }

    expect(receipts).to include("correction_receipts_unverified" => 1, "payable_lines_corrected" => 0, "payable_lines_unallocated" => 1,
      "entry_acknowledgements_missing" => 1, "intact" => false)
  end

  it "fails when the correction's receipt payload is a non-empty array, which the model never checks field by field" do
    tamper! do
      TimeTrackingCorrectionReceipt.where(time_tracking_correction_disposition_id: disposition.id).update_all(payload: [ { "status" => "committed" } ])
    end
    expect(disposition.time_tracking_correction_receipt.reload).to be_valid

    expect(receipts).to include("correction_receipts_unverified" => 1, "payable_lines_corrected" => 0, "payable_lines_unallocated" => 1,
      "intact" => false)
  end

  it "fails when the correction's receipt is missing" do
    tamper! { TimeTrackingCorrectionReceipt.where(time_tracking_correction_disposition_id: disposition.id).delete_all }

    expect(receipts).to include("correction_receipts_missing" => 1, "payable_lines_unallocated" => 1, "intact" => false)
  end

  it "fails when the disposition no longer matches its frozen line" do
    tamper! { TimeTrackingCorrectionDisposition.where(id: disposition.id).update_all(total_hours: -2, regular_hours: -2) }

    expect(receipts).to include("correction_dispositions_unverified" => 1, "payable_lines_unallocated" => 1, "intact" => false)
  end

  # The correction is confirmed before the batch is applied: the batch stays
  # previewed, so none of its lines are owed yet, and its correction is still
  # verified against its own payload and receipt.
  context "with the correction confirmed on a batch not yet applied" do
    let(:apply_mixed_batch) { false }

    it "passes, verifying the correction without treating it as a stray line of an applied batch" do
      expect(next_import.reload.status).to eq("previewed")
      report = restorer.restore(snapshot_id: snapshot.id)
      expect(report.dig("sections", "receipts")).to include(
        "payable_lines_expected" => 1, "payable_lines_corrected" => 0, "correction_dispositions" => 1,
        "correction_dispositions_unverified" => 0, "correction_receipts_missing" => 0, "correction_receipts_unverified" => 0,
        "correction_lines_unreconciled" => 0, "intact" => true
      )
      expect(report).to include("intact" => true), report["failed_sections"].inspect
    end

    it "still fails when that correction's receipt no longer proves it" do
      receipt = disposition.time_tracking_correction_receipt
      tamper! { receipt.update_columns(payload: receipt.payload.merge("total_hours" => "-2.0", "regular_hours" => "-2.0")) }
      expect(receipts).to include("correction_receipts_unverified" => 1, "intact" => false)
    end
  end
end
