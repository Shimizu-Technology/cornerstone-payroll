# frozen_string_literal: true

require "rails_helper"

RSpec.describe ExternalWorkforceHistory::Conversion::Reconciliation do
  include ExternalWorkforceConversionHelpers

  let(:organization) { create(:organization) }
  let(:company) { aire_demo_company(organization: organization) }
  let(:admin) { create(:user, role: :org_admin, organization: organization, company: company, clerk_id: "user_recon_admin") }
  let!(:ana) { create(:employee, company: company, first_name: "Ana", last_name: "Cruz") }
  let(:rec) { ->(type, payload) { bundle_record(type, payload) } }
  let(:in_company) { ->(&block) { TenantScope.with_company(company.id, &block) } }
  let(:ana_row) { aire_worker(11, first_name: "Ana", last_name: "Cruz", uuid: "11111111-1111-4111-8111-111111111111").merge("approval_group" => "Front desk") }
  let(:cara_row) { aire_worker(13, first_name: "Cara", last_name: "Diaz", uuid: "33333333-3333-4333-8333-333333333333") }

  before { enable_phone_clock_for!(company, admin) }

  def history
    [
      rec.call("worker", ana_row), rec.call("worker", cara_row),
      rec.call("time_category", aire_category(1, name: "Front desk")),
      rec.call("schedule_time_preset", aire_preset(41, label: "Opening")),
      rec.call("schedule", aire_schedule(51, user_id: 11, work_date: "2026-12-22")),
      rec.call("leave_request", aire_leave_request(71, user_id: 11).merge("reason" => "Family event")),
      rec.call("leave_request", aire_leave_request(72, user_id: 13).merge("reason" => "Move house")),
      rec.call("time_entry", aire_entry(501, user_id: 11, approval_status: "approved", approved_by_id: 3, approved_at: "2026-11-04T01:00:00.000Z",
        overtime_status: "approved")),
      rec.call("time_entry", aire_entry(502, user_id: 11, clock_in_at: "2026-11-03T22:00:00.000Z", clock_out_at: "2026-11-04T04:00:00.000Z", hours: "5.50",
        approval_status: "denied", approved_by_id: 3, approved_at: "2026-11-05T01:00:00.000Z", approval_note: "Not worked")),
      rec.call("time_entry", aire_entry(503, user_id: 11, clock_in_at: "2026-11-04T22:00:00.000Z", clock_out_at: "2026-11-05T06:30:00.000Z", hours: "7.50")),
      rec.call("time_entry", aire_entry(504, user_id: 13, hours: "8.00")),
      rec.call("time_entry", aire_entry(505, user_id: 11, hours: "3.00").merge("clock_in_at" => nil, "clock_out_at" => nil)),
      rec.call("review_batch", aire_batch(1)), rec.call("review_batch_item", aire_batch_item(11, review_batch_id: 1, time_entry_id: 501)),
      rec.call("payroll_batch", { "id" => 5, "status" => "committed" }), rec.call("setting", aire_setting(90, "default_pay_period", "biweekly"))
    ]
  end

  def entity(report, name)
    report[:entities].find { |row| row[:entity] == name }
  end

  it "compares source and target counts and hours across every entity and names each record that differs" do
    snapshot = import_history!(company, admin, history)
    match_worker!(company, admin, 11, ana)
    convert_snapshot!(company, admin, snapshot)
    report = reconcile(company, snapshot)

    # 502 was denied in AIRE, so it is kept as evidence and never becomes a shift.
    expect(entity(report, "time_entries")).to include(source_count: 5, converted: 2, unmatched: 3, failed: 0, not_attempted: 0, unexplained_difference: 0)
    expect(entity(report, "breaks")).to include(source_count: 0)
    expect(entity(report, "categories")).to include(source_count: 1, converted: 1)
    expect(entity(report, "schedules")).to include(source_count: 1, converted: 1)
    expect(entity(report, "schedule_presets")).to include(source_count: 1, converted: 1)
    expect(entity(report, "review_batches")).to include(source_count: 1, converted: 1)
    expect(entity(report, "leave_requests")).to include(source_count: 2, converted: 1, unmatched: 1)
    expect(entity(report, "sites_and_location_rules")).to include(source_count: 0)

    hours = report[:hours]
    expect(hours).to include(source_total_hours: "32.00", unmatched_source_hours: "16.50", converted_native_hours: "16.00", unexplained_hours_difference_seconds: 0)
    # 503 records 7.5 hours but its times give 8: shown as an explained disagreement, not hidden.
    expect(hours[:explained_source_disagreement_seconds]).to eq(1800)
    expect(report[:approvals]).to include(source_by_status: { "approved" => 1, "denied" => 1, "pending" => 3 },
      converted_native_by_status: { "approved" => 1, "pending" => 1 },
      unmatched_source_by_status: { "denied" => 1, "pending" => 2 }, unexplained_difference: 0)
    expect(report[:approvals][:converted_native_overtime]).to include("approved" => 1)
    expect(report[:leave]).to include(open_other_source: 2, open_other_converted: 1, open_other_unmatched: 1)
    expect(report[:out_of_scope][:record_counts]).to include("payroll_batch" => 1, "setting_not_location" => 1)

    listed = report[:differences][:listed]
    expect(listed.map { |row| [ row[:record_type], row[:source_id], row[:reason_code] ] }).to include(
      [ "time_entry", "504", "worker_not_matched" ], [ "time_entry", "505", "no_worked_interval" ], [ "leave_request", "72", "worker_not_matched" ],
      [ "time_entry", "503", "source_hours_disagree_with_times" ], [ "time_entry", "502", "denied_in_aire" ]
    )
    expect(report[:unexplained_difference_total]).to eq(0)
    expect(report[:reconciled]).to be(true)
  end

  it "counts a record that was removed after conversion as an unexplained difference" do
    snapshot = import_history!(company, admin, history)
    match_worker!(company, admin, 11, ana)
    convert_snapshot!(company, admin, snapshot)
    in_company.call do
      ActiveRecord::Base.transaction do
        ActiveRecord::Base.connection.execute("SET LOCAL session_replication_role = replica")
        TimekeepingSchedulePreset.delete_all
      end
    end
    report = reconcile(company, snapshot)
    expect(entity(report, "schedule_presets")).to include(converted: 1, native_targets_present: 0, unexplained_difference: 1)
    expect(report[:reconciled]).to be(false)
  end

  it "is not reconciled while a retry is still pending, then reconciles after a partial conversion resumes" do
    snapshot = import_history!(company, admin, history)
    match_worker!(company, admin, 11, ana)
    convert_snapshot!(company, admin, snapshot, limit: 4)
    partial = reconcile(company, snapshot)
    expect(partial[:run]).to include(status: "in_progress")
    expect(partial[:reconciled]).to be(false)
    expect(entity(partial, "time_entries")[:not_attempted]).to eq(5)

    convert_snapshot!(company, admin, snapshot)
    cara = create(:employee, company: company, first_name: "Cara", last_name: "Diaz")
    match_worker!(company, admin, 13, cara)
    convert_snapshot!(company, admin, snapshot)
    final = reconcile(company, snapshot)
    expect(entity(final, "time_entries")).to include(converted: 3, unmatched: 2, unexplained_difference: 0)
    expect(final[:leave]).to include(open_other_converted: 2, open_other_unmatched: 0)
    expect(final[:unexplained_difference_total]).to eq(0)
    expect(final[:run]).to include(status: "completed_with_exceptions", attempt_count: 3)
  end

  it "reports a snapshot that was never converted without inventing numbers" do
    snapshot = import_history!(company, admin, history)
    report = reconcile(company, snapshot)
    expect(report[:run]).to be_nil
    expect(entity(report, "time_entries")).to include(source_count: 5, converted: 0, not_attempted: 5)
    expect(report[:reconciled]).to be(false)
  end

  describe "edge cases" do
    def converted_snapshot(records)
      snapshot = import_history!(company, admin, [ rec.call("worker", ana_row) ] + records)
      match_worker!(company, admin, 11, ana)
      convert_snapshot!(company, admin, snapshot)
      snapshot
    end

    it "lists an entry whose source recorded no hours instead of leaving an unexplained difference with nothing listed" do
      snapshot = converted_snapshot([ rec.call("time_entry", aire_entry(601, user_id: 11, hours: nil)) ])
      report = reconcile(company, snapshot)
      expect(report[:hours]).to include(unexplained_hours_difference_seconds: 0, explained_source_disagreement_seconds: 28_800, converted_native_hours: "8.00")
      expect(report[:differences][:listed]).to include(a_hash_including(kind: "hours_missing_in_source", source_id: "601", reason_code: "source_hours_missing", difference_seconds: 28_800))
      expect(report[:unexplained_difference_total]).to eq(0)
    end

    it "reads the overtime hours and leave of a snapshot that has not been converted" do
      batch_item = aire_batch_item(11, review_batch_id: 1, time_entry_id: 501).merge("overtime_hours" => "1.50")
      snapshot = import_history!(company, admin, [ rec.call("worker", ana_row), rec.call("time_entry", aire_entry(501, user_id: 11)),
                                                    rec.call("review_batch", aire_batch(1)), rec.call("review_batch_item", batch_item),
                                                    rec.call("leave_request", aire_leave_request(71, user_id: 11)) ])
      report = reconcile(company, snapshot)
      expect(report[:run]).to be_nil
      expect(report[:hours][:overtime]).to eq(review_batch_item_overtime_hours: "1.50")
      expect(report[:leave]).to include(open_other_source: 1, schedule_links: 0)
    end

    it "counts evidence whose stored bytes no longer match as an unexplained difference" do
      snapshot = converted_snapshot([ rec.call("time_category", aire_category(1, name: "Front desk")) ])
      expect(reconcile(company, snapshot)[:unexplained_difference_total]).to eq(0)
      allow_any_instance_of(ExternalWorkforceSnapshotRecord).to receive(:checksum_verified?).and_return(false)
      report = reconcile(company, snapshot)
      expect(entity(report, "categories")).to include(converted: 1, unexplained_difference: 1)
      expect(report[:reconciled]).to be(false)
    end

    it "counts a record with no outcome as unexplained once the run has finished" do
      snapshot = converted_snapshot([ rec.call("time_category", aire_category(1, name: "Front desk")), rec.call("time_category", aire_category(2, name: "Kitchen")) ])
      in_company.call do
        ActiveRecord::Base.transaction do
          ActiveRecord::Base.connection.execute("SET LOCAL session_replication_role = replica")
          ExternalWorkforceConversionItem.where(record_type: "time_category", source_id: "2").delete_all
        end
      end
      report = reconcile(company, snapshot)
      expect(report[:run]).to include(status: "completed")
      expect(entity(report, "categories")).to include(source_count: 2, converted: 1, not_attempted: 1, unexplained_difference: 1)
      expect(report[:reconciled]).to be(false)
    end

    it "loads each item's source record once instead of once per item" do
      records = (1..5).map { |id| rec.call("time_category", aire_category(id, name: "Category #{id}")) }
      snapshot = converted_snapshot(records)
      single_reads = 0
      callback = lambda do |*, payload|
        single_reads += 1 if payload[:sql].match?(/FROM "external_workforce_snapshot_records" WHERE "external_workforce_snapshot_records"."id" = \$1/)
      end
      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { reconcile(company, snapshot) }
      expect(single_reads).to eq(0)
    end
  end
end
