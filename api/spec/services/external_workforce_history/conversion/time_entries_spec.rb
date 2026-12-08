# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Converting historical time entries (p3.13 / #886)" do
  include ExternalWorkforceConversionHelpers

  let(:organization) { create(:organization) }
  let(:company) { aire_demo_company(organization: organization) }
  let(:admin) { create(:user, role: :org_admin, organization: organization, company: company, clerk_id: "user_time_admin") }
  let!(:ana) { create(:employee, company: company, first_name: "Ana", last_name: "Cruz") }
  let(:rec) { ->(type, payload) { bundle_record(type, payload) } }
  let(:in_company) { ->(&block) { TenantScope.with_company(company.id, &block) } }
  let(:ana_row) { aire_worker(11, first_name: "Ana", last_name: "Cruz", uuid: "11111111-1111-4111-8111-111111111111").merge("approval_group" => "Front desk") }

  before { enable_phone_clock_for!(company, admin) }

  def convert!(records)
    snapshot = import_history!(company, admin, [ rec.call("worker", ana_row), rec.call("time_category", aire_category(1, name: "Front desk")) ] + records)
    match_worker!(company, admin, 11, ana)
    convert_snapshot!(company, admin, snapshot)
    snapshot
  end

  def item(snapshot, type, id)
    conversion_items(company, snapshot).find { |row| row.record_type == type && row.source_id == id.to_s }
  end

  it "builds a completed shift from the exact worked timestamps with the source identity and checksum on every row" do
    entry = aire_entry(501, user_id: 11, time_category_id: 1, schedule_id: 7, original_employee_change: { "clock_out_at" => "2026-11-03T06:00:00.000Z" })
    snapshot = convert!([ rec.call("time_entry", entry), rec.call("time_entry_break", aire_break(601, time_entry_id: 501)) ])
    shift_item = item(snapshot, "time_entry", 501)
    expect(shift_item).to have_attributes(disposition: "converted", target_type: "TimekeepingShift")

    in_company.call do
      shift = TimekeepingShift.find(shift_item.target_id)
      expect(shift).to have_attributes(status: "completed", entry_source: "manual_recovery", timezone: "Pacific/Guam", worked_seconds: 8 * 3600,
        unpaid_break_seconds: 1800, clock_in_work_date: Date.new(2026, 11, 3))
      expect(shift.clocked_in_at).to eq(Time.utc(2026, 11, 2, 22, 0))
      expect(shift.clocked_out_at).to eq(Time.utc(2026, 11, 3, 6, 30))
      punches = shift.punches.order(:punch_type)
      expect(punches.map(&:capture_channel).uniq).to eq(%w[manual_recovery])
      origin = punches.first.metadata.fetch("external_origin")
      expect(origin).to include("source_system" => "aire", "record_type" => "time_entry", "source_id" => "501", "payload_sha256" => shift_item.payload_sha256,
        "entry_method" => "clock", "clock_source" => "kiosk")
      expect(punches.find { |punch| punch.punch_type == "clock_out" }.metadata).to include("original_employee_change" => { "clock_out_at" => "2026-11-03T06:00:00.000Z" })
      native_break = shift.breaks.sole
      expect(native_break).to have_attributes(status: "completed", duration_seconds: 1800, qualifying_unpaid_meal: true, paid: false)
      expect(item(snapshot, "time_entry_break", 601)).to have_attributes(disposition: "converted", target_id: native_break.id)
      expect(shift_item.facts).to include("source_hours" => "8.00", "effective_worked_seconds" => 28_800, "hours_difference_seconds" => 0, "source_schedule_id" => 7,
        "entry_method" => "clock", "clock_source" => "kiosk", "category_id" => TimekeepingWorkCategory.find_by!(name: "Front desk").id)
      expect(shift_item.facts.keys).not_to include("effective_rate_cents_snapshot", "hourly_rate_cents")
      expect(ExternalWorkforceConversionLink.where(link_type: "time_entry_category").count).to eq(1)
    end
  end

  it "keeps a prior approval with its note, time, original approver and overtime decision" do
    entry = aire_entry(502, user_id: 11, approval_status: "approved", approved_by_id: 3, approved_at: "2026-11-04T01:00:00.000Z",
      approval_note: "Checked against the roster", overtime_status: "approved", overtime_approved_by_id: 3, overtime_approved_at: "2026-11-04T01:05:00.000Z",
      overtime_note: "Covered a call-out")
    snapshot = convert!([ rec.call("time_entry", entry) ])
    in_company.call do
      decision = TimekeepingShiftReviewDecision.sole
      expect(decision).to have_attributes(review_status: "approved", overtime_authorization_status: "approved", decision_source: "manual",
        reason: "Checked against the roster", compensable_worked_seconds: 28_800, actor_user_id: admin.id)
      expect(decision.decided_at).to eq(Time.utc(2026, 11, 4, 1, 0))
      expect(decision.metadata["external_origin"]).to include("source_id" => "502")
      expect(decision.metadata).to include("source_approved_by_id" => 3, "source_overtime_approved_by_id" => 3, "source_overtime_note" => "Covered a call-out")
      expect(item(snapshot, "time_entry", 502).facts).to include("approval" => "approved", "overtime_authorization" => "approved", "decisions" => 1)
    end
  end

  it "turns payroll revisions into auditable corrections and keeps the entry's current times as the effective time" do
    first = aire_entry(503, user_id: 11, clock_in_at: "2026-11-02T22:00:00.000Z", clock_out_at: "2026-11-03T05:00:00.000Z", hours: "6.50")
    second = aire_entry(503, user_id: 11, clock_in_at: "2026-11-02T22:00:00.000Z", clock_out_at: "2026-11-03T06:00:00.000Z", hours: "7.50")
    current = aire_entry(503, user_id: 11, approval_status: "approved", approved_by_id: 3, approved_at: "2026-11-04T02:00:00.000Z", hours: "8.00")
    snapshot = convert!([
      rec.call("time_entry", current),
      rec.call("time_entry_revision", aire_revision(901, source_time_entry_id: 503, source_version: 1, snapshot: first)),
      rec.call("time_entry_revision", aire_revision(902, source_time_entry_id: 503, source_version: 2, snapshot: second, recorded_at: "2026-11-04T01:30:00.000Z")),
      rec.call("time_entry_revision", aire_revision(903, source_time_entry_id: 503, source_version: 3, snapshot: current, recorded_at: "2026-11-04T01:45:00.000Z"))
    ])
    in_company.call do
      shift = TimekeepingShift.sole
      expect(shift.clocked_out_at).to eq(Time.utc(2026, 11, 3, 5, 0)) # the earliest recorded state is what was punched
      corrections = TimekeepingShiftCorrection.where(shift_id: shift.id).order(:revision_number)
      expect(corrections.map { |row| [ row.revision_number, row.corrected_clocked_out_at ] }).to eq([ [ 1, Time.utc(2026, 11, 3, 6, 0) ], [ 2, Time.utc(2026, 11, 3, 6, 30) ] ])
      expect(corrections.last).to have_attributes(corrected_worked_seconds: 28_800, supersedes_correction_id: corrections.first.id, actor_user_id: admin.id)
      expect(TimekeepingShiftReviewDecision.sole).to have_attributes(shift_correction_id: corrections.last.id, target_source_revision: 2,
        compensable_worked_seconds: 28_800, review_status: "approved")
      expect(item(snapshot, "time_entry", 503).facts).to include("corrections" => 2, "effective_worked_seconds" => 28_800)
      expect(item(snapshot, "time_entry_revision", 901)).to have_attributes(disposition: "converted", target_type: "TimekeepingShift")
      expect(item(snapshot, "time_entry_revision", 902)).to have_attributes(disposition: "converted", target_type: "TimekeepingShiftCorrection", target_id: corrections.first.id)
      expect(item(snapshot, "time_entry_revision", 903)).to have_attributes(disposition: "converted", target_id: corrections.last.id)
    end
  end

  it "converts review batches and their items, including an undone batch decision, in order" do
    pending_after_undo = aire_entry(504, user_id: 11, approval_status: "pending")
    approved_entry = aire_entry(505, user_id: 11, clock_in_at: "2026-11-03T22:00:00.000Z", clock_out_at: "2026-11-04T06:30:00.000Z", work_date: "2026-11-04",
      approval_status: "approved", approved_by_id: 3, approved_at: "2026-11-05T01:00:00.000Z")
    snapshot = convert!([
      rec.call("time_entry", pending_after_undo), rec.call("time_entry", approved_entry),
      rec.call("review_batch", aire_batch(1, entry_count: 2)),
      rec.call("review_batch_item", aire_batch_item(11, review_batch_id: 1, time_entry_id: 504, undone_at: "2026-11-05T02:00:00.000Z")),
      rec.call("review_batch_item", aire_batch_item(12, review_batch_id: 1, time_entry_id: 505))
    ])
    in_company.call do
      batch = TimekeepingReviewBatch.sole
      expect(batch).to have_attributes(status: "active", requested_count: 2, review_status: "approved", request_fingerprint: item(snapshot, "review_batch", 1).payload_sha256)
      undone_shift = TimekeepingShift.find(item(snapshot, "time_entry", 504).target_id)
      decisions = TimekeepingShiftReviewDecision.where(shift_id: undone_shift.id).order(:decision_number)
      expect(decisions.map { |row| [ row.decision_source, row.review_status ] }).to eq([ %w[bulk_batch approved], %w[batch_undo pending] ])
      expect(decisions.map(&:review_batch_id).uniq).to eq([ batch.id ])
      expect(decisions.second.supersedes_decision_id).to eq(decisions.first.id)
      expect(item(snapshot, "review_batch_item", 11)).to have_attributes(disposition: "converted", target_type: "TimekeepingShiftReviewDecision", target_id: decisions.first.id)
      approved_decisions = TimekeepingShiftReviewDecision.where(shift_id: item(snapshot, "time_entry", 505).target_id)
      expect(approved_decisions.count).to eq(1) # the batch approval already is the current approval
      expect(approved_decisions.first.decision_source).to eq("bulk_batch")
    end
  end

  it "converts an undone review batch as undone" do
    entry = aire_entry(506, user_id: 11)
    snapshot = convert!([ rec.call("time_entry", entry), rec.call("review_batch", aire_batch(2, undone_at: "2026-11-06T01:00:00.000Z")),
                          rec.call("review_batch_item", aire_batch_item(21, review_batch_id: 2, time_entry_id: 506, undone_at: "2026-11-06T01:00:00.000Z")) ])
    in_company.call do
      expect(TimekeepingReviewBatch.sole).to have_attributes(status: "undone", undone_by_user_id: admin.id)
      expect(item(snapshot, "review_batch", 2).facts).to include("source_undone_by_id" => 3)
    end
  end

  describe "records that cannot convert without guessing" do
    it "names why and who resolves each one" do
      records = [
        rec.call("time_entry", aire_entry(510, user_id: 11, clock_in_at: nil, clock_out_at: nil).merge("clock_in_at" => nil, "clock_out_at" => nil, "hours" => "4.00")),
        rec.call("time_entry", aire_entry(511, user_id: 11).merge("clock_out_at" => nil)),
        rec.call("time_entry", aire_entry(512, user_id: 11, time_category_id: 99, clock_in_at: "2026-11-04T22:00:00.000Z", clock_out_at: "2026-11-05T06:30:00.000Z")),
        rec.call("time_entry", aire_entry(513, user_id: 11, approval_status: "sideways", clock_in_at: "2026-11-05T22:00:00.000Z", clock_out_at: "2026-11-06T06:30:00.000Z")),
        rec.call("time_entry_break", aire_break(611, time_entry_id: 999)),
        rec.call("time_entry_revision", aire_revision(911, source_time_entry_id: 998, source_version: 2, deleted: true, snapshot: aire_entry(998, user_id: 11)))
      ]
      snapshot = convert!(records)
      expectations = {
        510 => %w[no_worked_interval source_data], 511 => %w[open_time_entry source_data], 512 => %w[category_unmatched operator],
        513 => %w[approval_status_unsupported source_data]
      }
      expectations.each do |id, (code, owner)|
        expect(item(snapshot, "time_entry", id)).to have_attributes(disposition: "unmatched", reason_code: code, owner: owner)
      end
      expect(item(snapshot, "time_entry_break", 611)).to have_attributes(disposition: "unmatched", reason_code: "time_entry_missing", owner: "source_data")
      expect(item(snapshot, "time_entry_revision", 911)).to have_attributes(disposition: "unmatched", reason_code: "time_entry_missing")
      expect(in_company.call { TimekeepingShift.count }).to eq(0)
    end

    it "refuses time inside a locked pay period and converts it after the lock is lifted" do
      snapshot = import_history!(company, admin, [ rec.call("worker", ana_row), rec.call("time_entry", aire_entry(515, user_id: 11)) ])
      match_worker!(company, admin, 11, ana)
      lock = in_company.call do
        TimekeepingPeriodLock.create!(company: company, starts_on: Date.new(2026, 11, 1), ends_on: Date.new(2026, 11, 15), status: "locked",
          lock_reason: "Paid", locked_by_user: admin, locked_at: Time.current, action_key: "lock-1", request_fingerprint: "a" * 64)
      end
      convert_snapshot!(company, admin, snapshot)
      expect(item(snapshot, "time_entry", 515)).to have_attributes(disposition: "unmatched", reason_code: "period_locked", owner: "operator")
      expect(in_company.call { TimekeepingShift.count }).to eq(0)

      in_company.call { lock.update_columns(status: "unlocked", unlocked_by_user_id: admin.id, unlocked_at: Time.current, unlock_reason: "Reopened", unlock_action_key: "unlock-1") }
      convert_snapshot!(company, admin, snapshot)
      expect(item(snapshot, "time_entry", 515)).to have_attributes(disposition: "converted")
      expect(in_company.call { TimekeepingShift.count }).to eq(1)
    end

    it "needs a review group only when the entry carries approvals" do
      lone = aire_worker(12, first_name: "Ben", last_name: "Santos", uuid: "22222222-2222-4222-8222-222222222222")
      ben = create(:employee, company: company, first_name: "Ben", last_name: "Santos")
      snapshot = import_history!(company, admin, [ rec.call("worker", lone),
        rec.call("time_entry", aire_entry(520, user_id: 12)),
        rec.call("time_entry", aire_entry(521, user_id: 12, clock_in_at: "2026-11-04T22:00:00.000Z", clock_out_at: "2026-11-05T06:30:00.000Z",
          approval_status: "approved", approved_by_id: 3, approved_at: "2026-11-06T01:00:00.000Z")) ])
      match_worker!(company, admin, 12, ben)
      convert_snapshot!(company, admin, snapshot)
      expect(item(snapshot, "time_entry", 520)).to have_attributes(disposition: "converted")
      expect(item(snapshot, "time_entry", 521)).to have_attributes(disposition: "unmatched", reason_code: "no_review_group", owner: "worker_mapping")
    end
  end

  it "notes when AIRE's hours disagree with its own times without changing either" do
    snapshot = convert!([ rec.call("time_entry", aire_entry(530, user_id: 11, hours: "7.50")) ])
    expect(item(snapshot, "time_entry", 530).facts).to include("hours_difference_seconds" => 1800, "source_hours_seconds" => 27_000, "effective_worked_seconds" => 28_800)
  end
end
