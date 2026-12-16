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
      batch = TimekeepingReviewBatch.sole
      expect(batch).to have_attributes(
        status: "undone",
        undone_by_user_id: admin.id,
        undo_reason: "Undone in AIRE before conversion",
        undo_request_fingerprint: item(snapshot, "review_batch", 2).payload_sha256
      )
      expect(batch.undo_action_key).to be_present
      expect(item(snapshot, "review_batch", 2).facts).to include("source_undone_by_id" => 3)
    end
  end

  it "records a manual_recovery work choice (site + work category) for multi-rate native pay when the worker's assignment includes both" do
    records = [
      rec.call("setting", aire_setting(1, "site_name", "Main Kitchen")),
      rec.call("worker_time_category", aire_worker_category(21, user_id: 11, time_category_id: 1)),
      rec.call("time_entry", aire_entry(508, user_id: 11, time_category_id: 1))
    ]
    snapshot = convert!(records)
    shift_item = item(snapshot, "time_entry", 508)
    in_company.call do
      shift = TimekeepingShift.find(shift_item.target_id)
      category = TimekeepingWorkCategory.find_by!(name: "Front desk")
      site = TimekeepingSite.find_by!(name: "Main Kitchen")
      choice = shift.work_choice_record
      expect(choice).to have_attributes(
        capture_channel: "manual_recovery",
        work_category_id: category.id,
        site_id: site.id,
        actor_user_id: admin.id,
        employee_account_link_id: nil
      )
      expect(shift_item.facts).to include("category_id" => category.id, "site_id" => site.id)
      shares = Timekeeping::CategorySwitches.day_shares(shift, work_date: Date.new(2026, 11, 3), now: Time.utc(2026, 11, 4))
      expect(shares.map(&:first)).to eq([ category.id ])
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

  describe "breaks on a revised entry" do
    it "converts the shift and its revisions and leaves a break that only fits the revised hours unmatched, outside the shift's break time" do
      original = aire_entry(540, user_id: 11, clock_in_at: "2026-11-02T22:00:00.000Z", clock_out_at: "2026-11-03T02:00:00.000Z", break_minutes: 0, hours: "4.00")
      current = aire_entry(540, user_id: 11, clock_in_at: "2026-11-02T22:00:00.000Z", clock_out_at: "2026-11-03T06:30:00.000Z", break_minutes: 30, hours: "8.00")
      snapshot = convert!([
        rec.call("time_entry", current),
        rec.call("time_entry_revision", aire_revision(910, source_time_entry_id: 540, source_version: 1, snapshot: original)),
        rec.call("time_entry_break", aire_break(612, time_entry_id: 540, start_time: "2026-11-03T02:30:00.000Z", end_time: "2026-11-03T03:00:00.000Z"))
      ])
      entry = item(snapshot, "time_entry", 540)
      expect(entry).to have_attributes(disposition: "converted")
      expect(item(snapshot, "time_entry_break", 612)).to have_attributes(disposition: "unmatched", reason_code: "break_outside_shift", owner: "source_data")
      expect(item(snapshot, "time_entry_revision", 910)).to have_attributes(disposition: "converted")
      in_company.call do
        shift = TimekeepingShift.find(entry.target_id)
        expect(shift.clocked_out_at).to eq(Time.utc(2026, 11, 3, 2, 0))
        expect(shift.breaks.count).to eq(0)
        expect(shift.unpaid_break_seconds).to eq(0)
        expect(TimekeepingShiftCorrection.where(shift_id: shift.id).sole).to have_attributes(corrected_clocked_out_at: Time.utc(2026, 11, 3, 6, 30), corrected_worked_seconds: 30_600)
      end
      expect(entry.facts).to include("break_seconds" => 0, "effective_worked_seconds" => 30_600, "hours_difference_seconds" => 1800)
    end

    it "does not count a break that overlaps another in the shift's break time" do
      snapshot = convert!([
        rec.call("time_entry", aire_entry(541, user_id: 11, break_minutes: 60)),
        rec.call("time_entry_break", aire_break(613, time_entry_id: 541, start_time: "2026-11-03T02:00:00.000Z", end_time: "2026-11-03T02:30:00.000Z")),
        rec.call("time_entry_break", aire_break(614, time_entry_id: 541, start_time: "2026-11-03T02:15:00.000Z", end_time: "2026-11-03T02:45:00.000Z"))
      ])
      expect(item(snapshot, "time_entry_break", 614)).to have_attributes(disposition: "unmatched", reason_code: "overlapping_break")
      expect(item(snapshot, "time_entry_break", 613)).to have_attributes(disposition: "converted")
      expect(in_company.call { TimekeepingShift.sole.unpaid_break_seconds }).to eq(1800)
    end
  end

  describe "the native meal rule" do
    it "shows a break under 30 minutes as paid time instead of hiding it" do
      entry = aire_entry(542, user_id: 11, break_minutes: 20, hours: "8.1667")
      snapshot = convert!([ rec.call("time_entry", entry),
                            rec.call("time_entry_break", aire_break(615, time_entry_id: 542, start_time: "2026-11-03T02:00:00.000Z", end_time: "2026-11-03T02:20:00.000Z", duration_minutes: 20)) ])
      expect(item(snapshot, "time_entry_break", 615).facts).to include("paid" => true, "qualifying_unpaid_meal" => false, "duration_seconds" => 1200, "meal_rule_paid_seconds" => 1200)
      expect(item(snapshot, "time_entry", 542).facts).to include("meal_rule_paid_break_seconds" => 1200, "hours_difference_seconds" => 0)

      report = reconcile(company, snapshot)
      expect(report[:hours]).to include(meal_rule_paid_break_seconds: 1200, meal_rule_paid_break_hours: "0.33", unexplained_hours_difference_seconds: 0)
      row = report[:differences][:listed].find { |entry_row| entry_row[:reason_code] == "short_break_paid_under_meal_rule" }
      expect(row).to include(kind: "meal_rule_paid_break", record_type: "time_entry_break", source_id: "615", difference_seconds: 1200, owner: "operator")
      expect(report[:differences][:total]).to eq(1)
      expect(report[:unexplained_difference_total]).to eq(0)
    end

    it "does not list a 30 minute break, which is unpaid under the rule" do
      snapshot = convert!([ rec.call("time_entry", aire_entry(543, user_id: 11)), rec.call("time_entry_break", aire_break(616, time_entry_id: 543)) ])
      report = reconcile(company, snapshot)
      expect(report[:hours]).to include(meal_rule_paid_break_seconds: 0, meal_rule_paid_break_hours: "0.00")
      expect(report[:differences]).to include(total: 0)
    end
  end

  describe "overtime on an entry that is not decided" do
    it "refuses to drop a decided overtime status that has no approval to hang on" do
      snapshot = convert!([ rec.call("time_entry", aire_entry(544, user_id: 11, approval_status: "pending", overtime_status: "approved")),
                            rec.call("time_entry", aire_entry(547, user_id: 11, clock_in_at: "2026-11-04T22:00:00.000Z", clock_out_at: "2026-11-05T06:30:00.000Z",
                              approval_status: "pending", overtime_status: "denied_unauthorized")) ])
      expect(item(snapshot, "time_entry", 544)).to have_attributes(disposition: "unmatched", reason_code: "overtime_without_approval", owner: "source_data")
      expect(item(snapshot, "time_entry", 547)).to have_attributes(disposition: "unmatched", reason_code: "overtime_without_approval", owner: "source_data")
      expect(in_company.call { TimekeepingShift.count }).to eq(0)
    end

    it "converts an unreviewed pending/pending overtime shift with no decision and reconciles it, even for a worker with no review group" do
      lone = aire_worker(12, first_name: "Ben", last_name: "Santos", uuid: "22222222-2222-4222-8222-222222222222")
      ben = create(:employee, company: company, first_name: "Ben", last_name: "Santos")
      snapshot = import_history!(company, admin, [ rec.call("worker", lone),
        rec.call("time_entry", aire_entry(548, user_id: 12, approval_status: "pending", overtime_status: "pending")) ])
      match_worker!(company, admin, 12, ben)
      convert_snapshot!(company, admin, snapshot)

      shift_item = item(snapshot, "time_entry", 548)
      expect(shift_item).to have_attributes(disposition: "converted", target_type: "TimekeepingShift")
      expect(shift_item.facts).to include("overtime_status" => "pending", "approval" => "pending", "overtime_authorization" => "not_applicable")
      expect(in_company.call { TimekeepingShiftReviewDecision.where(shift_id: shift_item.target_id).count }).to eq(0)
      report = reconcile(company, snapshot)
      expect(report[:approvals]).to include(unexplained_difference: 0)
      expect(report).to include(reconciled: true, unexplained_difference_total: 0)
    end

    it "still converts a pending entry with no overtime" do
      snapshot = convert!([ rec.call("time_entry", aire_entry(545, user_id: 11, approval_status: "pending", overtime_status: "none")) ])
      expect(item(snapshot, "time_entry", 545)).to have_attributes(disposition: "converted")
    end

    it "reports an overtime decision that changed after conversion as an unexplained approval difference" do
      snapshot = convert!([ rec.call("time_entry", aire_entry(546, user_id: 11, approval_status: "approved", approved_by_id: 3, approved_at: "2026-11-04T01:00:00.000Z", overtime_status: "approved")) ])
      expect(reconcile(company, snapshot)[:approvals]).to include(unexplained_difference: 0)
      in_company.call do
        ActiveRecord::Base.transaction do
          ActiveRecord::Base.connection.execute("SET LOCAL session_replication_role = replica")
          TimekeepingShiftReviewDecision.update_all(overtime_authorization_status: "denied_unauthorized")
        end
      end
      expect(reconcile(company, snapshot)[:approvals]).to include(unexplained_difference: 1)
    end
  end

  describe "time-only entries" do
    def timed(id, start_time:, end_time:, work_date: "2026-11-03", hours: "8.00")
      aire_entry(id, user_id: 11, work_date: work_date, hours: hours, break_minutes: 0).merge("clock_in_at" => nil, "clock_out_at" => nil, "start_time" => start_time, "end_time" => end_time)
    end

    it "does not invent a 24 hour shift from an identical start and end" do
      snapshot = convert!([ rec.call("time_entry", timed(550, start_time: "08:00:00", end_time: "08:00:00")) ])
      expect(item(snapshot, "time_entry", 550)).to have_attributes(disposition: "unmatched", reason_code: "invalid_interval", owner: "source_data")
      expect(in_company.call { TimekeepingShift.count }).to eq(0)
    end

    it "still rolls an end before the start over midnight" do
      snapshot = convert!([ rec.call("time_entry", timed(551, start_time: "22:00:00", end_time: "06:00:00")) ])
      expect(item(snapshot, "time_entry", 551)).to have_attributes(disposition: "converted")
      shift = in_company.call { TimekeepingShift.sole }
      expect(shift.clocked_out_at - shift.clocked_in_at).to eq(8.hours)
    end

    # AIRE's time_entries.start_time/end_time are UTC clock times. Its pay reads them with
    # Payroll::PayableIntervals.bounds: each is shown in Guam and anchored on work_date, and an
    # end at or before the start moves to the next day. These expectations are that method's output.
    describe "UTC clock times read the way AIRE pays them" do
      def guam(*parts) = ActiveSupport::TimeZone["Pacific/Guam"].local(*parts)

      def shift_for(snapshot, id)
        TimekeepingShift.find(item(snapshot, "time_entry", id).target_id)
      end

      it "keeps a morning that crosses UTC midnight on its Guam work date (W05, Nov 30)" do
        rows = [
          timed(2709, start_time: "23:30:00", end_time: "00:30:00", work_date: "2026-11-30", hours: "1.00"),
          timed(2710, start_time: "01:00:00", end_time: "03:00:00", work_date: "2026-11-30", hours: "2.00"),
          timed(2711, start_time: "03:00:00", end_time: "04:30:00", work_date: "2026-11-30", hours: "1.50"),
          timed(2712, start_time: "05:00:00", end_time: "06:48:00", work_date: "2026-11-30", hours: "1.80")
        ]
        snapshot = convert!(rows.map { |row| rec.call("time_entry", row) })
        expected = {
          2709 => [ guam(2026, 11, 30, 9, 30), guam(2026, 11, 30, 10, 30) ], 2710 => [ guam(2026, 11, 30, 11, 0), guam(2026, 11, 30, 13, 0) ],
          2711 => [ guam(2026, 11, 30, 13, 0), guam(2026, 11, 30, 14, 30) ], 2712 => [ guam(2026, 11, 30, 15, 0), guam(2026, 11, 30, 16, 48) ]
        }
        in_company.call do
          expected.each do |id, (from, to)|
            expect(item(snapshot, "time_entry", id)).to have_attributes(disposition: "converted")
            shift = shift_for(snapshot, id)
            expect([ shift.clocked_in_at, shift.clocked_out_at ]).to eq([ from, to ])
            expect([ shift.clock_in_work_date, shift.clock_out_work_date ]).to eq([ Date.new(2026, 11, 30), Date.new(2026, 11, 30) ])
          end
          expect(shift_for(snapshot, 2709).clocked_in_at).to eq(Time.utc(2026, 11, 29, 23, 30))
        end
        expect(rows.sum { |row| item(snapshot, "time_entry", row["id"]).facts["hours_difference_seconds"] }).to eq(0)
        expect(reconcile(company, snapshot)).to include(reconciled: true, unexplained_difference_total: 0)
      end

      it "carries a shift straddling Guam midnight into the next Guam day" do
        snapshot = convert!([ rec.call("time_entry", timed(2720, start_time: "13:30:00", end_time: "15:30:00", work_date: "2026-11-03", hours: "2.00")) ])
        in_company.call do
          shift = shift_for(snapshot, 2720)
          expect([ shift.clocked_in_at, shift.clocked_out_at ]).to eq([ guam(2026, 11, 3, 23, 30), guam(2026, 11, 4, 1, 30) ])
          expect([ shift.clocked_in_at, shift.clocked_out_at ]).to eq([ Time.utc(2026, 11, 3, 13, 30), Time.utc(2026, 11, 3, 15, 30) ])
          expect([ shift.clock_in_work_date, shift.clock_out_work_date ]).to eq([ Date.new(2026, 11, 3), Date.new(2026, 11, 4) ])
          expect(shift.worked_seconds).to eq(2 * 3600)
        end
      end

      it "does not collide a short next-day entry with the previous day's shift (W02, Nov 21/22)" do
        snapshot = convert!([
          rec.call("time_entry", timed(2600, start_time: "21:00:00", end_time: "04:00:00", work_date: "2026-11-21", hours: "7.00")),
          rec.call("time_entry", timed(2601, start_time: "01:00:00", end_time: "02:12:00", work_date: "2026-11-22", hours: "1.20"))
        ])
        expect(item(snapshot, "time_entry", 2600)).to have_attributes(disposition: "converted")
        expect(item(snapshot, "time_entry", 2601)).to have_attributes(disposition: "converted")
        in_company.call do
          expect([ shift_for(snapshot, 2600).clocked_in_at, shift_for(snapshot, 2600).clocked_out_at ]).to eq([ guam(2026, 11, 21, 7, 0), guam(2026, 11, 21, 14, 0) ])
          expect([ shift_for(snapshot, 2601).clocked_in_at, shift_for(snapshot, 2601).clocked_out_at ]).to eq([ guam(2026, 11, 22, 11, 0), guam(2026, 11, 22, 12, 12) ])
        end
        expect(reconcile(company, snapshot)).to include(reconciled: true, unexplained_difference_total: 0)
      end

      it "honors seconds and an explicit offset on the clock time" do
        snapshot = convert!([ rec.call("time_entry", timed(2730, start_time: "2000-01-01T22:00:30.000Z", end_time: "08:00:00+10:00", hours: "1.99")) ])
        in_company.call do
          shift = shift_for(snapshot, 2730)
          expect([ shift.clocked_in_at, shift.clocked_out_at ]).to eq([ guam(2026, 11, 3, 8, 0, 30), guam(2026, 11, 3, 8, 0) + 1.day ])
        end
      end
    end
  end

  describe "denied entries" do
    # W01, Nov 23: the manager denied 2576 (filed as "Other"); the worker re-filed the same
    # hours as 2677 under "Admin Duties" and that one was approved.
    def w01_records(location: true)
      times = { start_time: "21:45:00", end_time: "03:00:00" }
      entry = lambda do |id, category, status|
        aire_entry(id, user_id: 11, work_date: "2026-11-23", hours: "5.25", break_minutes: 0, time_category_id: category, approval_status: status,
          approved_by_id: 3, approved_at: "2026-11-24T01:00:00.000Z").merge("clock_in_at" => nil, "clock_out_at" => nil, "start_time" => times[:start_time],
            "end_time" => times[:end_time], "entry_method" => "manual", "clock_source" => nil)
      end
      settings = [
        [ 91, "clock_in_location_name", "AIRE Services Guam" ], [ 92, "clock_in_location_latitude", "13.4787886" ],
        [ 93, "clock_in_location_longitude", "144.79611939999998" ], [ 94, "clock_in_location_radius_meters", "75" ], [ 95, "clock_in_location_enforced", "true" ]
      ]
      [
        rec.call("worker", ana_row), rec.call("time_category", aire_category(4, name: "Admin Duties")), rec.call("time_category", aire_category(8, name: "Other")),
        rec.call("worker_time_category", aire_worker_category(41, user_id: 11, time_category_id: 4)),
        rec.call("worker_time_category", aire_worker_category(48, user_id: 11, time_category_id: 8)),
        rec.call("time_entry", entry.call(2576, 8, "denied")), rec.call("time_entry", entry.call(2677, 4, "approved"))
      ] + (location ? settings.map { |id, key, value| rec.call("setting", aire_setting(id, key, value)) } : [])
    end

    it "keeps a denied entry as evidence only, so the approved re-filed entry with the same hours converts with its work choice" do
      snapshot = import_history!(company, admin, w01_records)
      match_worker!(company, admin, 11, ana)
      convert_snapshot!(company, admin, snapshot)

      expect(item(snapshot, "time_entry", 2576)).to have_attributes(disposition: "unmatched", reason_code: "denied_in_aire", owner: "source_data", target_id: nil)
      approved = item(snapshot, "time_entry", 2677)
      expect(approved).to have_attributes(disposition: "converted", target_type: "TimekeepingShift")
      in_company.call do
        shift = TimekeepingShift.sole
        expect(shift.id).to eq(approved.target_id)
        expect(shift).to have_attributes(status: "completed", worked_seconds: 5.25 * 3600, clock_in_work_date: Date.new(2026, 11, 23))
        expect([ shift.clocked_in_at, shift.clocked_out_at ]).to eq([ Time.utc(2026, 11, 22, 21, 45), Time.utc(2026, 11, 23, 3, 0) ])
        choice = shift.work_choice_record
        expect(choice).to have_attributes(capture_channel: "manual_recovery", work_category_id: TimekeepingWorkCategory.find_by!(name: "Admin Duties").id,
          site_id: TimekeepingSite.find_by!(name: "AIRE Services Guam").id)
        expect(TimekeepingWorkChoiceRecord.count).to eq(1)
        expect(TimekeepingShiftReviewDecision.sole).to have_attributes(shift_id: shift.id, review_status: "approved")
        # Nothing for the denied entry: no shift, punch or decision holds its time.
        expect(TimekeepingPunch.where(shift_id: shift.id).count).to eq(TimekeepingPunch.count)
      end

      report = reconcile(company, snapshot)
      expect(report[:approvals]).to include(converted_native_by_status: { "approved" => 1 }, unmatched_source_by_status: { "denied" => 1 }, unexplained_difference: 0)
      expect(report[:hours]).to include(unmatched_source_hours: "5.25", converted_native_hours: "5.25", unexplained_hours_difference_seconds: 0)
      expect(report[:differences][:listed]).to include(a_hash_including(record_type: "time_entry", source_id: "2576", reason_code: "denied_in_aire"))
      expect(report).to include(reconciled: true, unexplained_difference_total: 0)
    end

    it "records no work choice without the converted kiosk location, which is what left real AIRE data with none" do
      snapshot = import_history!(company, admin, w01_records(location: false))
      match_worker!(company, admin, 11, ana)
      convert_snapshot!(company, admin, snapshot)
      expect(item(snapshot, "time_entry", 2677)).to have_attributes(disposition: "converted")
      expect(in_company.call { TimekeepingWorkChoiceRecord.count }).to eq(0)
    end

    it "leaves a denied entry's break, revision and review batch item unmatched with it and still reconciles" do
      denied = aire_entry(2590, user_id: 11, approval_status: "denied", approved_by_id: 3, approved_at: "2026-11-04T01:00:00.000Z")
      snapshot = convert!([
        rec.call("time_entry", denied),
        rec.call("time_entry_break", aire_break(690, time_entry_id: 2590)),
        rec.call("time_entry_revision", aire_revision(990, source_time_entry_id: 2590, source_version: 1, snapshot: aire_entry(2590, user_id: 11, hours: "7.50"))),
        rec.call("review_batch", aire_batch(9)),
        rec.call("review_batch_item", aire_batch_item(91, review_batch_id: 9, time_entry_id: 2590))
      ])

      expect(item(snapshot, "time_entry", 2590)).to have_attributes(disposition: "unmatched", reason_code: "denied_in_aire")
      { "time_entry_break" => 690, "time_entry_revision" => 990, "review_batch_item" => 91 }.each do |type, id|
        child = item(snapshot, type, id)
        expect(child).to have_attributes(disposition: "unmatched", reason_code: "parent_unmatched", owner: "source_data", target_id: nil)
        expect(child.facts).to include("parent_reason_code" => "denied_in_aire")
      end
      expect(in_company.call { [ TimekeepingShift.count, TimekeepingBreak.count, TimekeepingShiftCorrection.count, TimekeepingShiftReviewDecision.count ] }).to eq([ 0, 0, 0, 0 ])

      report = reconcile(company, snapshot)
      %w[time_entries breaks revisions_and_corrections review_batch_items].each do |entity|
        expect(report[:entities].find { |row| row[:entity] == entity }).to include(converted: 0, unmatched: 1, not_attempted: 0, unexplained_difference: 0)
      end
      expect(report).to include(reconciled: true, unexplained_difference_total: 0)
    end

    it "treats rejected and declined like denied" do
      snapshot = convert!([
        rec.call("time_entry", aire_entry(2580, user_id: 11, approval_status: "rejected")),
        rec.call("time_entry", aire_entry(2581, user_id: 11, clock_in_at: "2026-11-04T22:00:00.000Z", clock_out_at: "2026-11-05T06:30:00.000Z", approval_status: "declined"))
      ])
      expect(item(snapshot, "time_entry", 2580)).to have_attributes(disposition: "unmatched", reason_code: "denied_in_aire")
      expect(item(snapshot, "time_entry", 2581)).to have_attributes(disposition: "unmatched", reason_code: "denied_in_aire")
      expect(in_company.call { TimekeepingShift.count }).to eq(0)
    end
  end

  describe "overlapping shifts" do
    it "leaves the later of two overlapping entries unmatched for an operator instead of failing it" do
      snapshot = convert!([
        rec.call("time_entry", aire_entry(560, user_id: 11)),
        rec.call("time_entry", aire_entry(561, user_id: 11, clock_in_at: "2026-11-03T02:00:00.000Z", clock_out_at: "2026-11-03T10:00:00.000Z", break_minutes: 0))
      ])
      expect(item(snapshot, "time_entry", 560)).to have_attributes(disposition: "converted")
      expect(item(snapshot, "time_entry", 561)).to have_attributes(disposition: "unmatched", reason_code: "overlapping_shift", owner: "operator")
      expect(in_company.call { TimekeepingShift.count }).to eq(1)
    end
  end

  describe "review batches" do
    def batch_snapshot(records) = convert!(records)

    it "records an overtime-only batch as approved and reads each batch's items from one shared index" do
      index_reads = 0
      allow(ExternalWorkforceSnapshotRecord).to receive(:where).and_wrap_original do |original, *args|
        index_reads += 1 if args.first.is_a?(Hash) && args.first[:record_type] == "review_batch_item" && caller.any? { |line| line.include?("review_batch_items") }
        original.call(*args)
      end
      snapshot = batch_snapshot([
        rec.call("time_entry", aire_entry(570, user_id: 11, overtime_status: "none")),
        rec.call("time_entry", aire_entry(571, user_id: 11, clock_in_at: "2026-11-04T22:00:00.000Z", clock_out_at: "2026-11-05T06:30:00.000Z")),
        rec.call("review_batch", aire_batch(3)), rec.call("review_batch", aire_batch(4)), rec.call("review_batch", aire_batch(5)),
        rec.call("review_batch_item", aire_batch_item(31, review_batch_id: 3, time_entry_id: 570, approved_time: false, approved_overtime: true)),
        rec.call("review_batch_item", aire_batch_item(41, review_batch_id: 4, time_entry_id: 571, approved_time: false, approved_overtime: false))
      ])
      expect(index_reads).to eq(1) # three batches, one read of their items
      expect(item(snapshot, "review_batch", 3)).to have_attributes(disposition: "converted")
      expect(in_company.call { TimekeepingReviewBatch.sole }).to have_attributes(review_status: "approved")
      # No batch ever becomes "needs correction" because it had nothing to approve.
      expect(item(snapshot, "review_batch", 4)).to have_attributes(disposition: "unmatched", reason_code: "review_batch_not_an_approval", owner: "source_data")
      expect(item(snapshot, "review_batch", 5)).to have_attributes(disposition: "unmatched", reason_code: "review_batch_not_an_approval")
    end

    it "retries a batch item on its own once its batch has converted, keeping the shift and its approval" do
      entry = aire_entry(572, user_id: 11, approval_status: "approved", approved_by_id: 3, approved_at: "2026-11-06T01:00:00.000Z")
      records = [ rec.call("time_entry", entry), rec.call("review_batch", aire_batch(6)),
                  rec.call("review_batch_item", aire_batch_item(61, review_batch_id: 6, time_entry_id: 572)) ]
      invalid = TimekeepingReviewBatch.new.tap(&:valid?)
      allow(TimekeepingReviewBatch).to receive(:create!).and_raise(ActiveRecord::RecordInvalid.new(invalid))
      snapshot = convert!(records)
      expect(item(snapshot, "review_batch", 6)).to have_attributes(disposition: "failed", reason_code: "record_invalid")
      entry_item = item(snapshot, "time_entry", 572)
      expect(entry_item).to have_attributes(disposition: "converted")
      expect(item(snapshot, "review_batch_item", 61)).to have_attributes(disposition: "unmatched", reason_code: "review_batch_unmatched")
      expect(in_company.call { TimekeepingShiftReviewDecision.pluck(:decision_source) }).to eq(%w[manual])

      allow(TimekeepingReviewBatch).to receive(:create!).and_call_original
      convert_snapshot!(company, admin, snapshot)
      expect(item(snapshot, "review_batch", 6)).to have_attributes(disposition: "converted")
      expect(item(snapshot, "time_entry", 572)).to have_attributes(disposition: "converted", target_id: entry_item.target_id, attempt_count: 1)
      batch_item = item(snapshot, "review_batch_item", 61)
      expect(batch_item).to have_attributes(disposition: "converted", target_type: "TimekeepingShiftReviewDecision")
      in_company.call do
        expect(TimekeepingShift.count).to eq(1)
        decisions = TimekeepingShiftReviewDecision.order(:decision_number)
        expect(decisions.map { |row| [ row.decision_source, row.review_status ] }).to eq([ %w[manual approved], %w[bulk_batch approved] ])
        expect(decisions.last).to have_attributes(id: batch_item.target_id, review_batch_id: TimekeepingReviewBatch.sole.id, supersedes_decision_id: decisions.first.id)
      end
    end
  end
end
