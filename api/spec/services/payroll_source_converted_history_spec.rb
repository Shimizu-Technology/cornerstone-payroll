# frozen_string_literal: true

require "rails_helper"

# W-F PR 5 (design 2.5): converted AIRE history. Conversion saves a versioned
# fingerprint of each converted shift; an unedited converted shift never
# starts a hold, and a version 4 seal that excludes converted history stays
# fresh after its dates are converted.
RSpec.describe PayrollSourceFreshness::ConvertedHistory do
  include ExternalWorkforceConversionHelpers
  include PayrollSourceFreshnessFixture
  include PeriodOwnershipFenceHelpers

  let(:organization) { create(:organization) }
  let(:company) { aire_demo_company(organization: organization) }
  let(:admin) { create(:user, role: :org_admin, organization: organization, company: company, clerk_id: "user_wf_pr5_admin") }
  let(:employee) { native_employee!(company, first_name: "Ana", last_name: "Cruz") }
  let(:activation) { native_activation!(company, admin) }
  let(:worker_row) { aire_worker(11, first_name: "Ana", last_name: "Cruz", uuid: "11111111-1111-4111-8111-111111111111") }
  let(:freshness) { PayrollSourceFreshness }

  before do
    ensure_verified_test_tax_years(2026)
    enable_phone_clock_for!(company, admin)
  end

  around do |example|
    previous = ENV.fetch(PayrollSourceFreshness::HOLD_RULE_ENV, nil)
    example.run
  ensure
    previous.nil? ? ENV.delete(PayrollSourceFreshness::HOLD_RULE_ENV) : ENV[PayrollSourceFreshness::HOLD_RULE_ENV] = previous
  end

  def in_company(&) = TenantScope.with_company(company.id, &)

  # Converts one AIRE time entry for the worker on Tuesday Nov 3 (inside the
  # fixture period's first workweek). Returns [snapshot, shift].
  def convert!(entries = [ aire_entry(501, user_id: 11) ], extra: [])
    employee
    records = [ bundle_record("worker", worker_row) ] + entries.map { |row| bundle_record("time_entry", row) } + extra
    snapshot = import_history!(company, admin, records)
    match_worker!(company, admin, 11, employee)
    convert_snapshot!(company, admin, snapshot)
    [ snapshot, in_company { TimekeepingShift.order(:id).last } ]
  end

  def shift_item(snapshot)
    conversion_items(company, snapshot).find { |row| row.record_type == "time_entry" }
  end

  def unedited?(shift)
    in_company { described_class.unedited_shift_ids(company.id, [ shift.id ]).include?(shift.id) }
  end

  def correct!(shift, hours)
    apply_shift_correction!(company: company, shift: shift, activation: activation, actor: admin, worked_hours: hours)
  end

  def native_day!(shift_ids, hours: 8, work_date: Date.new(2026, 11, 3))
    TenantScope.as_system(reason: "spec") do
      create(:daily_time_record, employee: employee, company: company, work_date: work_date,
        source: DailyTimeRecord::NATIVE_CLOCK_SOURCE, ledger_key: DailyTimeRecord::NATIVE_CLOCK_LEDGER_KEY,
        actual_worked_hours: hours, scheduled_hours: 0, projection_fingerprint: SecureRandom.hex(32),
        projection_evidence: { "contributing_shifts" => shift_ids.map { |id| { "shift_id" => id } },
          "worked_seconds" => (hours * 3600).to_i })
    end
  end

  def review_group
    @review_group ||= in_company do
      TimekeepingReviewGroup.find_by(company_id: company.id, name: "Converted checks") ||
        TimekeepingReviewGroup.create!(company: company, name: "Converted checks", status: "active", created_by_user: admin)
    end
  end

  # Adds one row of the given evidence kind to the shift, as a manager's
  # later edit would (design 2.5: any of them makes the shift count as time).
  def add_evidence!(kind, shift)
    in_company do
      shift.reload
      date = shift.clock_in_work_date
      week = date - date.wday.days
      tag = "#{kind}-#{shift.id}-#{SecureRandom.hex(3)}"
      case kind
      when :break
        TimekeepingBreak.create!(company: company, clock_subject: shift.clock_subject, employee_id: employee.id, shift: shift,
          module_switch_id: shift.module_switch_id, actor_user: admin, capture_channel: "manual_recovery",
          break_type: "paid_rest", status: "completed", paid: true, qualifying_unpaid_meal: false, fully_relieved: true,
          started_at: shift.clocked_in_at + 2.hours, ended_at: shift.clocked_in_at + 2.hours + 10.minutes,
          start_work_date: date, end_work_date: date, workweek_started_on: week, timezone: "Pacific/Guam",
          start_action_key: "#{tag}-s", end_action_key: "#{tag}-e", minimum_unpaid_meal_seconds: 1800, duration_seconds: 600)
      when :review
        number = TimekeepingShiftReviewDecision.where(shift_id: shift.id).maximum(:decision_number).to_i + 1
        TimekeepingShiftReviewDecision.create!(company: company, clock_subject: shift.clock_subject, employee_id: employee.id,
          shift: shift, module_switch_id: shift.module_switch_id, review_group: review_group, actor_user: admin,
          decision_number: number, target_source_revision: 0, review_status: "approved",
          overtime_authorization_status: "not_applicable", compensable_worked_seconds: shift.worked_seconds,
          reason: "Checked against the schedule", action_key: tag, request_fingerprint: Digest::SHA256.hexdigest(tag),
          decided_at: Time.current)
      when :category_switch
        category = TimekeepingWorkCategory.find_by(company_id: company.id, name: "Prep") ||
          TimekeepingWorkCategory.create!(company: company, name: "Prep", status: "active", created_by_user: admin)
        # The insert trigger only accepts a switch on a shift that is still
        # open; this one is closed history, so the trigger is bypassed for
        # this one row (the evidence reads it the same way).
        connection = ActiveRecord::Base.connection
        connection.execute("SET LOCAL session_replication_role = replica")
        TimekeepingWorkCategorySwitch.create!(company: company, clock_subject: shift.clock_subject, shift: shift,
          employee: employee, sequence_number: 1, to_work_category: category, to_work_category_name: "Prep",
          switched_at: shift.clocked_in_at + 1.hour, work_date: date, timezone: "Pacific/Guam",
          capture_channel: "manual_recovery", actor_user: admin, client_action_key: tag,
          request_fingerprint: Digest::SHA256.hexdigest(tag), reason: "Moved to prep", created_at: Time.current)
        connection.execute("SET LOCAL session_replication_role = origin")
      when :exception
        TimekeepingShiftException.create!(company: company, clock_subject: shift.clock_subject, employee: employee,
          shift: shift, module_switch_id: shift.module_switch_id, actor_user: admin, exception_type: "meal_waiver",
          authority_kind: "worker_report", capture_channel: "manual_recovery", work_date: date,
          workweek_started_on: week, timezone: "Pacific/Guam", worker_consented: true, employer_consented: false,
          reason: "Worker waived the meal", evidence_summary: "Told the manager", client_action_key: tag,
          recorded_at: Time.current)
      end
    end
  end

  # A regular run on the fixture dates, committed with no seals (as if it
  # committed before anyone had a clock subject).
  def unsealed_committed_run!
    period = calculated_native_period!(company: company, employee: employee, actor: admin)
    in_company do
      period.update_columns(status: "committed", approved_at: 2.minutes.ago, approved_by_id: admin.id,
        committed_at: 1.minute.ago, committed_by_id: admin.id)
    end
    period.reload
  end

  def hold_code(period, mode: "on")
    in_company { PayrollSourceFreshness.new(period.reload, hold_rule: mode).missing_seal_hold_code }
  end

  it "is in the code (Timekeeping::GoLiveGuard lifts the AIRE block on it)" do
    expect(freshness.excludes_converted_history?).to be(true)
    expect(freshness::EVIDENCE_VERSION).to eq(4)
  end

  describe "the fingerprint" do
    it "is saved with its version at conversion and matches until the shift's evidence changes" do
      snapshot, shift = convert!
      facts = shift_item(snapshot).facts
      expect(facts).to include(described_class::FINGERPRINT_VERSION_KEY => 1)
      expect(facts[described_class::FINGERPRINT_KEY]).to match(/\A[0-9a-f]{64}\z/)
      expect(unedited?(shift)).to be(true)

      correct!(shift, 7)
      expect(unedited?(shift)).to be(false)
    end

    it "counts a shift as time when the version is missing or unknown, or the fingerprint is gone" do
      snapshot, shift = convert!
      item = shift_item(snapshot)
      original = item.facts
      [
        original.except(described_class::FINGERPRINT_VERSION_KEY),
        original.merge(described_class::FINGERPRINT_VERSION_KEY => 99),
        original.merge(described_class::FINGERPRINT_VERSION_KEY => "1"),
        original.except(described_class::FINGERPRINT_KEY)
      ].each do |facts|
        in_company { item.update_columns(facts: facts) }
        expect(unedited?(shift)).to be(false), facts.inspect
      end
      in_company { item.update_columns(facts: original) }
      expect(unedited?(shift)).to be(true)
    end

    %i[break review category_switch exception].each do |kind|
      it "counts the shift as time again once a #{kind.to_s.tr('_', ' ')} is added, and the hold returns" do
        _snapshot, shift = convert!
        period = unsealed_committed_run!
        expect(unedited?(shift)).to be(true)
        expect(hold_code(period)).to be_nil

        add_evidence!(kind, shift)

        expect(unedited?(shift)).to be(false)
        expect(hold_code(period)).to eq("payroll_source_unconfirmed")
      end
    end

    it "keeps the old recipe for an old version when the evidence grows a new kind" do
      _snapshot, shift = convert!
      stub_const("#{described_class}::FINGERPRINT_KINDS", described_class::FINGERPRINT_KINDS.merge(2 => %w[shift]))
      expect(unedited?(shift)).to be(true)
    end

    it "is refreshed by a later pass that adds review decisions, and left alone when the shift was edited in between" do
      entry = aire_entry(572, user_id: 11, approval_status: "approved", approved_by_id: 3, approved_at: "2026-11-06T01:00:00.000Z")
      records = [ bundle_record("review_batch", aire_batch(6)), bundle_record("review_batch_item", aire_batch_item(61, review_batch_id: 6, time_entry_id: 572)) ]
      in_company { TimekeepingReviewGroup.create!(company: company, name: "Front desk", status: "active", created_by_user: admin) }
      failing = TimekeepingReviewBatch.new.tap(&:valid?)
      allow(TimekeepingReviewBatch).to receive(:create!).and_raise(ActiveRecord::RecordInvalid.new(failing))
      worker_row["approval_group"] = "Front desk"
      snapshot, shift = convert!([ entry ], extra: records)
      before = shift_item(snapshot).facts[described_class::FINGERPRINT_KEY]
      expect(unedited?(shift)).to be(true)

      allow(TimekeepingReviewBatch).to receive(:create!).and_call_original
      convert_snapshot!(company, admin, snapshot)
      after = shift_item(snapshot).facts[described_class::FINGERPRINT_KEY]
      expect(in_company { TimekeepingShiftReviewDecision.where(shift_id: shift.id).count }).to eq(2)
      expect(after).not_to eq(before)
      expect(unedited?(shift)).to be(true)
    end

    it "leaves an edited shift's fingerprint alone on a later pass, so it stays edited" do
      entry = aire_entry(573, user_id: 11, approval_status: "approved", approved_by_id: 3, approved_at: "2026-11-06T01:00:00.000Z")
      records = [ bundle_record("review_batch", aire_batch(7)), bundle_record("review_batch_item", aire_batch_item(71, review_batch_id: 7, time_entry_id: 573)) ]
      in_company { TimekeepingReviewGroup.create!(company: company, name: "Front desk", status: "active", created_by_user: admin) }
      failing = TimekeepingReviewBatch.new.tap(&:valid?)
      allow(TimekeepingReviewBatch).to receive(:create!).and_raise(ActiveRecord::RecordInvalid.new(failing))
      worker_row["approval_group"] = "Front desk"
      snapshot, shift = convert!([ entry ], extra: records)
      before = shift_item(snapshot).facts[described_class::FINGERPRINT_KEY]
      add_evidence!(:break, shift)
      expect(in_company { TimekeepingBreak.where(shift_id: shift.id).count }).to eq(1)
      expect(unedited?(shift)).to be(false)

      allow(TimekeepingReviewBatch).to receive(:create!).and_call_original
      convert_snapshot!(company, admin, snapshot)
      expect(shift_item(snapshot).facts[described_class::FINGERPRINT_KEY]).to eq(before)
      expect(unedited?(shift)).to be(false)
    end
  end

  describe "conversion subjects and locks" do
    it "creates the batch's clock subjects and locks them before the first write" do
      order = []
      allow_any_instance_of(ExternalWorkforceHistory::Conversion::Context).to receive(:lock_batch_subjects!).and_wrap_original do |original, *args|
        original.call(*args).tap do |locked|
          order << [ :locked, locked.map(&:employee_id) ]
        end
      end
      allow_any_instance_of(ExternalWorkforceHistory::Conversion::ItemWriter).to receive(:process).and_wrap_original do |original, record|
        order << [ :process, record.record_type ]
        original.call(record)
      end
      convert!
      first_lock = order.index { |event| event.first == :locked && event.last.include?(employee.id) }
      first_write = order.index { |event| event.first == :process }
      expect(first_lock).not_to be_nil
      expect(first_lock).to be < first_write
    end

    it "inserts only the clock subjects that are missing, and none when all exist" do
      snapshot, shift = convert!
      ctx = ExternalWorkforceHistory::Conversion::Context.new(company: company, actor: admin, activation: activation, run: nil,
        snapshot: snapshot)
      worker = in_company { ExternalWorkforceSnapshotRecord.find_by!(snapshot_id: snapshot.id, record_type: "worker") }
      expect(TimekeepingClockSubject).not_to receive(:insert_all)
      locked = in_company { TimekeepingClockSubject.transaction { ctx.lock_batch_subjects!([ worker ]) } }
      expect(locked.map(&:id)).to eq([ shift.clock_subject_id ])
    end

    it "finds a clock subject another writer created between its read and its insert" do
      employee
      existing = in_company { TimekeepingClockSubject.create!(company: company, subject_kind: "employee", employee: employee) }
      ctx = ExternalWorkforceHistory::Conversion::Context.allocate
      ctx.instance_variable_set(:@company, company)
      calls = 0
      allow(TimekeepingClockSubject).to receive(:find_by).and_wrap_original do |original, *args|
        calls += 1
        calls == 1 ? nil : original.call(*args)
      end
      expect(in_company { ctx.clock_subject!(employee) }).to eq(existing)
      expect(in_company { TimekeepingClockSubject.where(company_id: company.id, employee_id: employee.id).count }).to eq(1)
    end
  end

  describe "holds on runs with no seal (2.5 items 1 and 3)" do
    it "never holds for unedited converted history, and holds again once it is edited" do
      _snapshot, shift = convert!
      period = unsealed_committed_run!

      expect(hold_code(period)).to be_nil
      correct!(shift, 7)
      expect(hold_code(period)).to eq("payroll_source_unconfirmed")
    end

    it "treats a worksheet day as converted only when every contributing shift is unedited converted" do
      _snapshot, shift = convert!
      period = unsealed_committed_run!
      native_day!([ shift.id ])
      expect(hold_code(period)).to be_nil

      other = native_shift!(company: company, subject: shift.clock_subject, activation: activation, work_date: Date.new(2026, 11, 22))
      native_day!([ shift.id, other.id ], work_date: Date.new(2026, 11, 4))
      expect(hold_code(period)).to eq("payroll_source_unconfirmed")
    end

    it "never reads a worksheet day with no contributing shifts as converted" do
      expect(described_class.converted_daily_record?(DailyTimeRecord.new(projection_evidence: { "contributing_shifts" => [] }), Set[1])).to be(false)
      expect(described_class.converted_daily_record?(DailyTimeRecord.new(projection_evidence: { "cleared_shift_ids" => [ 1 ] }), Set[1])).to be(false)
      expect(described_class.converted_daily_record?(DailyTimeRecord.new(projection_evidence: { "contributing_shifts" => [ { "shift_id" => 1 } ] }), Set[1])).to be(true)
    end

    it "counts a worksheet day as time when any contributing entry is malformed" do
      [
        [ { "shift_id" => 1 }, { "shift_id" => "bad" } ],
        [ { "shift_id" => 1 }, "1" ],
        [ { "shift_id" => 1 }, nil ],
        [ { "shift_id" => 1 }, {} ],
        { "shift_id" => 1 }
      ].each do |traces|
        record = DailyTimeRecord.new(projection_evidence: { "contributing_shifts" => traces })
        expect(described_class.converted_daily_record?(record, Set[1])).to be(false), traces.inspect
      end
    end

    %w[in_progress failed].each do |status|
      it "never holds for converted history from a conversion run that is #{status.tr('_', ' ')}" do
        snapshot, shift = convert!
        in_company { ExternalWorkforceConversionRun.where(company_id: company.id, snapshot_id: snapshot.id).update_all(status: status, failure_code: (status == "failed" ? "spec_failure" : nil)) }
        period = unsealed_committed_run!

        expect(unedited?(shift)).to be(true)
        expect(hold_code(period)).to be_nil
        correct!(shift, 7)
        expect(hold_code(period)).to eq("payroll_source_unconfirmed")
      end
    end
  end

  describe "version 4 seals (2.5 item 4)" do
    def sealed_legacy_run!
      clock_subject!(company, employee)
      period = calculated_native_period!(company: company, employee: employee, actor: admin)
      in_company do
        lifecycle(period, admin).approve!
        lifecycle(period.reload, admin).commit!
      end
      period.reload
    end

    def seals(period)
      in_company { PayrollSourceSeal.where(pay_period_id: period.id).order(:id).to_a }
    end

    # Rewrites the run's seals as a version 3 seal recorded before PR 5 would
    # have (append-only, so the trigger is bypassed for this transaction only).
    def downgrade_to_version_3!(period)
      connection = ActiveRecord::Base.connection
      rows = seals(period)
      TenantScope.as_system(reason: "spec: a seal recorded before evidence version 4") do
        rows.each do |seal|
          evidence = seal.evidence.except("version_3_source_digest", "exclude_converted_history").merge("version" => 3)
          connection.execute("SET LOCAL session_replication_role = replica")
          connection.execute(<<~SQL.squish)
            UPDATE payroll_source_seals SET evidence = #{connection.quote(evidence.to_json)}::jsonb,
              source_digest = #{connection.quote(seal.evidence.fetch('version_3_source_digest'))} WHERE id = #{Integer(seal.id)}
          SQL
          connection.execute("SET LOCAL session_replication_role = origin")
        end
      end
    end

    def last_legacy_seal_blockers(period, seal)
      verifier = Timekeeping::Cutover::LastLegacyCloseVerifier.allocate
      verifier.instance_variable_set(:@period, period)
      verifier.instance_variable_set(:@blockers, [])
      verifier.instance_variable_set(:@proof, {})
      in_company do
        current = PayrollSourceFreshness.new(period.reload).evidence
        verifier.send(:verify_seal, seal, current, seal.sealed_by_id, seal.sealed_at)
      end
      verifier.instance_variable_get(:@blockers)
    end

    it "records the exclusion once, inherits it at commit, and stays fresh after the run's dates are converted" do
      period = sealed_legacy_run!
      staff, commit = seals(period)
      expect([ staff.stage, commit.stage ]).to eq(%w[staff_approval commit])
      [ staff, commit ].each do |seal|
        expect(seal.evidence).to include("version" => 4, "exclude_converted_history" => true)
        expect(seal.evidence.keys).to include("version_3_source_digest", "version_2_source_digest", "version_1_source_digest")
      end
      expect(commit.source_digest).to eq(staff.source_digest)

      _snapshot, shift = convert!
      %w[off on].each do |mode|
        ENV[PayrollSourceFreshness::HOLD_RULE_ENV] = mode
        status = in_company { PayrollSourceFreshness.new(period.reload).status_payload }
        expect(status).to include("state" => "fresh", "release_allowed" => true)
        expect(in_company { PayrollSourceFreshness.release_blocker(period) }).to be_nil
      end

      in_company do
        current = PayrollSourceFreshness.new(period).evidence
        # Counting the converted rows would make it stale; so would a version 3 reading.
        expect(current.as_of(4, exclude_converted_history: false).source_digest).not_to eq(commit.source_digest)
        expect(current.as_of(3).source_digest).not_to eq(commit.evidence["version_3_source_digest"])
        expect(current.as_of(4, exclude_converted_history: true).source_digest).to eq(commit.source_digest)
      end

      # Once the converted shift is edited it counts as a change.
      correct!(shift, 7)
      status = in_company { PayrollSourceFreshness.new(period.reload).status_payload }
      expect(status).to include("state" => "stale", "code" => "payroll_source_changed")
    end

    it "stays fresh when converted overtime in the last workweek is projected, with native time after the period end (2.8)" do
      employee
      in_company do
        create(:employee_work_profile, employee: employee, company: company, confirmed_by: admin,
          mixed_rate_pay_basis: "weighted_average_778_115")
        create(:employee_wage_rate, employee: employee, label: "Desk", rate: 20, is_primary: true)
        create(:employee_wage_rate, employee: employee, label: "Night", rate: 30)
      end
      period = sealed_legacy_run!
      commit = seals(period).last
      expect(commit.material_ended_on).to eq(PayrollSourceFreshnessFixture::PERIOD_END)

      # 14 hours on each of Sunday Nov 15 to Tuesday Nov 17 (the period end): 42
      # hours in the last workweek, so overtime by the period end at two rates.
      entries = [ 15, 16, 17 ].each_with_index.map do |day, index|
        aire_entry(610 + index, user_id: 11, work_date: "2026-11-#{day}", hours: "14.00", break_minutes: 0,
          clock_in_at: "2026-11-#{day - 1}T22:00:00.000Z", clock_out_at: "2026-11-#{day}T12:00:00.000Z")
      end
      convert!(entries)
      converted = in_company { TimekeepingShift.where(company_id: company.id).order(:id).last(3) }
      expect(converted.map(&:clock_in_work_date)).to eq([ 15, 16, 17 ].map { |day| Date.new(2026, 11, day) })
      expect(unedited?(converted.first)).to be(true)
      converted.each { |shift| native_day!([ shift.id ], hours: 14, work_date: shift.clock_in_work_date) }
      # Thursday Nov 19: native time after the period end, inside its last workweek.
      native_shift!(company: company, subject: converted.first.clock_subject, activation: activation, work_date: Date.new(2026, 11, 19))

      span_end = Date.new(2026, 11, 21)
      in_company do
        service = PayrollSourceFreshness.new(period.reload)
        # Counting the converted days, the worker's later days would matter.
        expect(service.send(:trailing_material_employee_ids, [ employee.id ], span_end)).to include(employee.id)
        expect(service.status_payload).to include("state" => "fresh")
        expect(PayrollSourceFreshness.release_blocker(period)).to be_nil
      end

      # The same run reads as changed if the converted days are not left out
      # of that decision.
      allow_any_instance_of(PayrollSourceFreshness).to receive(:converted_trailing_record_ids).and_return(Set.new)
      expect(in_company { PayrollSourceFreshness.new(period.reload).status_payload }).to include("state" => "stale")
    end

    it "keeps verifying a version 3 seal until its dates are converted, as documented" do
      period = sealed_legacy_run!
      downgrade_to_version_3!(period)
      commit = seals(period).last
      expect(commit.evidence["version"]).to eq(3)
      expect(PayrollSourceFreshness.stored_exclusion(commit)).to be(false)

      in_company { expect { PayrollSourceFreshness.new(period.reload).verify_for_release! }.not_to raise_error }
      expect(last_legacy_seal_blockers(period, commit)).to be_empty

      # Simulate history converted before the conversion entry point had
      # this guard. Even then, release and Last Legacy Close fail closed.
      allow(PayrollSourceSeal).to receive(:pre_v4_commit).and_return(PayrollSourceSeal.none)
      convert!
      in_company do
        expect { PayrollSourceFreshness.new(period.reload).verify_for_release! }
          .to raise_error(PayrollSourceFreshness::StaleError) { |error| expect(error.code).to eq("payroll_source_changed") }
      end
      expect(last_legacy_seal_blockers(period, commit)).to eq([ "stale_source_seal" ])
    end

    it "LastLegacyCloseVerifier proves the sealed reading, which converting the run's dates doesn't change" do
      period = sealed_legacy_run!
      commit = seals(period).last
      proof = lambda do
        verifier = Timekeeping::Cutover::LastLegacyCloseVerifier.allocate
        verifier.instance_variable_set(:@period, period.reload)
        verifier.instance_variable_set(:@company_id, company.id)
        verifier.instance_variable_set(:@period_id, period.id)
        verifier.instance_variable_set(:@blockers, [])
        verifier.instance_variable_set(:@proof, {})
        in_company { verifier.send(:verify_approvals) }
        [ verifier.instance_variable_get(:@proof)[:source_sha256], verifier.instance_variable_get(:@blockers) ]
      end

      before, = proof.call
      expect(before).to eq(commit.source_digest)
      convert!
      after, blockers = proof.call
      expect(after).to eq(before)
      expect(blockers).not_to include("stale_source_seal", "converted_history_not_excluded")
    end

    it "uses the stored value, never the fence as it is now" do
      period = sealed_legacy_run!
      convert!
      force_fence!(company, admin, state: "activating_native", effective_on: PayrollSourceFreshnessFixture::PERIOD_START)

      in_company do
        service = PayrollSourceFreshness.new(period.reload)
        expect(service.send(:native_owned_period?)).to be(true)
        expect(service.status_payload).to include("state" => "fresh")
      end
    end

    it "chooses no exclusion for a run paid from native time or a native-owned period" do
      period = calculated_native_period!(company: company, employee: employee, actor: admin)
      in_company do
        expect(PayrollSourceFreshness.new(period).send(:decided_exclusion)).to be(true)
        period.payroll_items.update_all(timekeeping_source: Timekeeping::NativePayApply::TIMEKEEPING_SOURCE)
        expect(PayrollSourceFreshness.new(period.reload).send(:decided_exclusion)).to be(false)
        period.payroll_items.update_all(timekeeping_source: nil)
      end
      force_fence!(company, admin, state: "activating_native", effective_on: PayrollSourceFreshnessFixture::PERIOD_START)
      in_company { expect(PayrollSourceFreshness.new(period.reload).send(:decided_exclusion)).to be(false) }
    end

    it "inherits within an approval and never passes on nil from an older seal" do
      period = calculated_native_period!(company: company, employee: employee, actor: admin)
      service = in_company { PayrollSourceFreshness.new(period) }
      seal = ->(evidence) { instance_double(PayrollSourceSeal, evidence: evidence) }
      allow(service).to receive(:decided_exclusion).and_return(true)

      allow(service).to receive(:staff_seal).and_return(seal.call("version" => 4, "exclude_converted_history" => false))
      allow(service).to receive(:approval_seal).and_return(nil)
      expect(service.send(:exclusion_for_seal, "commit")).to be(false)
      expect(service.send(:exclusion_for_seal, "client_approval")).to be(false)
      expect(service.send(:exclusion_for_seal, "staff_approval")).to be(true)

      allow(service).to receive(:staff_seal).and_return(seal.call("version" => 3))
      expect(service.send(:exclusion_for_seal, "commit")).to be(false)
      allow(service).to receive(:staff_seal).and_return(seal.call("version" => 4))
      expect(service.send(:exclusion_for_seal, "commit")).to be(false)
      allow(service).to receive(:staff_seal).and_return(nil)
      expect(service.send(:exclusion_for_seal, "commit")).to be(true)
    end

    it "fails closed for a version 4 record without the field" do
      period = sealed_legacy_run!
      commit = seals(period).last
      broken = instance_double(PayrollSourceSeal, evidence: commit.evidence.except("exclude_converted_history"))
      expect(PayrollSourceFreshness.stored_exclusion(broken)).to eq(:missing)
      expect(PayrollSourceFreshness.stored_exclusion(instance_double(PayrollSourceSeal, evidence: { "version" => 3 }))).to be(false)

      in_company do
        current = PayrollSourceFreshness.new(period).evidence
        missing = current.as_of(4, exclude_converted_history: :missing)
        expect(missing.source_digest).not_to eq(commit.source_digest)
        expect([ current.as_of(4, exclude_converted_history: false).source_digest,
          current.as_of(4, exclude_converted_history: true).source_digest ]).not_to include(missing.source_digest)
      end
    end

    it "LastLegacyCloseVerifier passes the stored value to as_of and requires the exclusion on a version 4 seal" do
      period = sealed_legacy_run!
      convert!
      staff = seals(period).first
      verifier = Timekeeping::Cutover::LastLegacyCloseVerifier.allocate
      verifier.instance_variable_set(:@period, period)
      verifier.instance_variable_set(:@blockers, [])
      verifier.instance_variable_set(:@proof, {})
      in_company do
        current = PayrollSourceFreshness.new(period.reload).evidence
        verifier.send(:verify_seal, staff, current, staff.sealed_by_id, staff.sealed_at)
        expect(verifier.instance_variable_get(:@blockers)).to be_empty

        counted = instance_double(PayrollSourceSeal, staff.attributes.symbolize_keys.slice(:id, :sealed_by_id, :sealed_at,
          :payable_revision_digest, :source_digest, :native_manifest_digest, :spanning_started_on, :spanning_ended_on,
          :material_ended_on).merge(evidence: staff.evidence.merge("exclude_converted_history" => false), entries: staff.entries))
        verifier.send(:verify_seal, counted, current, staff.sealed_by_id, staff.sealed_at)
        expect(verifier.instance_variable_get(:@blockers)).to include("converted_history_not_excluded", "stale_source_seal")
      end
    end

    it "FirstNativeCloseVerifier flags a version 4 seal that excluded converted history" do
      period = sealed_legacy_run!
      verifier = Timekeeping::Cutover::FirstNativeCloseVerifier.allocate
      verifier.instance_variable_set(:@pay_period, period)
      verifier.instance_variable_set(:@company, company)
      verifier.instance_variable_set(:@active_items, period.payroll_items.to_a)
      verifier.instance_variable_set(:@blockers, [])
      in_company { verifier.send(:check_approval_freshness) }
      codes = verifier.instance_variable_get(:@blockers).map { |row| row["code"] }
      expect(codes.count("converted_history_excluded")).to eq(2)
    end
  end
end
