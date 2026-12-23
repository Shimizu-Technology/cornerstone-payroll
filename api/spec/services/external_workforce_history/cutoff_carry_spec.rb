# frozen_string_literal: true

require "rails_helper"

# p3.15 (#888): AIRE cutoff history, effective cutoff state and cutoff
# acknowledgments carried into the native p3.06 tables.
RSpec.describe ExternalWorkforceHistory::CutoffCarry do
  include_context "cutoff carry fixture"

  let(:records) { aire_cutoff_records }
  let!(:snapshot_id) { import_verified_snapshot!(records, key: "aire-cutoff-2026-12-16", company: company, actor: org_admin) }

  before { match_workers! }

  def events
    in_company { TimekeepingCutoffEvent.order(:notice_version).to_a }
  end

  def acks
    in_company { TimekeepingCutoffAcknowledgement.order(:id).to_a }
  end

  def ledger(record_type = nil)
    in_company do
      scope = ExternalWorkforceCutoffCarryRecord.order(:record_type, :source_id)
      record_type ? scope.where(record_type: record_type) : scope
    end
  end

  def state
    in_company do
      [ TimekeepingCutoff.all.map(&:attributes), TimekeepingCutoffEvent.count, TimekeepingCutoffAcknowledgement.count,
        ExternalWorkforceCutoffCarryRecord.count ]
    end
  end

  it "keeps every historical change traceable with its values, reason, actor and original time" do
    result = carry(snapshot_id)

    expect(result).to include(dry_run: false)
    expect(result[:counts]).to include("carried_events" => 2, "skipped" => 1)
    first, second = events
    expect(first).to have_attributes(
      action: "change", notice_version: 1, reason: "Holiday week", cutoff_at: guam.local(2026, 12, 17, 20),
      previous_cutoff_at: policy_cutoff, policy_cutoff_at: policy_cutoff, created_at: Time.iso8601("2026-12-10T09:00:00+10:00"),
      actor_user_id: nil, external_actor_label: "Chels (org_admin, Payroll)"
    )
    expect(second).to have_attributes(
      notice_version: 2, reason: "Payroll cutoff moved for staffing", cutoff_at: guam.local(2026, 12, 17, 21),
      previous_cutoff_at: guam.local(2026, 12, 17, 20), created_at: Time.iso8601("2026-12-12T15:30:00+10:00"),
      actor_user_id: nil, external_actor_label: "Ben Santos (owner, AIRE)"
    )
    expect(events.map(&:request_id).uniq.size).to eq(2)
    expect(events.map(&:external_carry_record_id)).to all(be_present)
    expect(ledger("payroll_calendar_period_revision").map { |row| [ row.source_id, row.disposition, row.reason_code ] }).to eq(
      [ [ "401", "carried", "carried" ], [ "402", "carried", "carried" ], [ "403", "skipped", "not_a_cutoff_change" ] ]
    )
    expect(ledger("payroll_calendar_period_revision").first).to have_attributes(
      pay_period_id: pay_period.id, native_type: "TimekeepingCutoffEvent", native_id: first.id, notice_version: 1,
      payload_sha256: in_company { ExternalWorkforceSnapshotRecord.find_by!(record_type: "payroll_calendar_period_revision", source_id: "401").payload_sha256 }
    )
  end

  it "carries the effective cutoff and its notice into the native cutoff row" do
    carry(snapshot_id)

    row = in_company { TimekeepingCutoff.sole }
    expect(row).to have_attributes(pay_period_id: pay_period.id, cutoff_source: "override", notice_version: 2,
      override_cutoff_at: guam.local(2026, 12, 17, 21))
    resolved = in_company { Timekeeping::Cutoff.active(company) }
    expect(resolved).to have_attributes(cutoff_at: guam.local(2026, 12, 17, 21), notice_version: 2, source: "override")
    expect(resolved.notice_id).to eq([ pay_period.id, 2, guam.local(2026, 12, 17, 21).to_i ].join("."))
  end

  it "carries the manager's and the kiosk worker's acknowledgment of the notice in effect, exactly" do
    result = carry(snapshot_id)

    expect(result[:counts]).to include("carried_acknowledgements" => 3)
    resolved = in_company { Timekeeping::Cutoff.active(company) }
    in_company do
      expect(Timekeeping::Cutoff.acknowledged?(resolved, "24h", user: manager)).to be(true)
      expect(Timekeeping::Cutoff.acknowledged?(resolved, "24h", employee: worker)).to be(true)
      expect(Timekeeping::Cutoff.acknowledged?(resolved, "4h", user: manager)).to be(false)
      expect(Timekeeping::Cutoff.acknowledged?(resolved, "locked", employee: worker)).to be(false)
    end
    manager_ack = acks.find { |ack| ack.user_id == manager.id }
    expect(manager_ack).to have_attributes(surface: "staff", stage: "24h", notice_version: 2, cutoff_at: guam.local(2026, 12, 17, 21),
      acknowledged_at: Time.iso8601("2026-12-16T22:00:00+10:00"), employee_id: nil)
    kiosk_ack = acks.find { |ack| ack.employee_id == worker.id && ack.notice_version == 2 }
    expect(kiosk_ack).to have_attributes(surface: "kiosk", stage: "24h", user_id: nil,
      acknowledged_at: Time.iso8601("2026-12-16T23:15:00+10:00"))
    # The earlier 8 PM notice's acknowledgment is kept against that notice, not the current one.
    expect(acks.find { |ack| ack.employee_id == worker.id && ack.notice_version == 1 }).to have_attributes(
      cutoff_at: guam.local(2026, 12, 17, 20), stage: "24h")
    carried = ledger("payroll_cutoff_acknowledgement").find { |row| row.source_id == "501" }
    expect(carried).to have_attributes(disposition: "carried", native_type: "TimekeepingCutoffAcknowledgement", native_id: manager_ack.id,
      notice_version: 2)
    expect(carried.notice_digest).to eq(Digest::SHA256.hexdigest("#{pay_period.id}.2.#{guam.local(2026, 12, 17, 21).to_i}:24h"))
  end

  it "records an explicit disposition for an unmapped actor and a publication that is not in the snapshot, and attaches nothing to the wrong person" do
    result = carry(snapshot_id)

    expect(result[:counts]).to include("unresolved" => 2, "unmapped_actors" => 1)
    unresolved = ledger("payroll_cutoff_acknowledgement").select(&:unresolved?)
    expect(unresolved.map { |row| [ row.source_id, row.reason_code ] }).to eq([ %w[504 unmapped_actor], %w[505 publication_not_found] ])
    expect(unresolved.first.reason_detail).to include("AIRE user 13 is unmatched, not matched to an employee")
    expect(result[:manifest]["items"]["unresolved"].map { |item| item.slice("source_id", "reason_code") }).to contain_exactly(
      { "source_id" => "504", "reason_code" => "unmapped_actor" }, { "source_id" => "505", "reason_code" => "publication_not_found" }
    )
    expect(acks.size).to eq(3)
    expect(acks.map { |ack| [ ack.user_id, ack.employee_id ] }).to all(satisfy { |ids| ids.compact.size == 1 })
  end

  it "never attaches a manager's acknowledgment until their Payroll sign-in is verified" do
    in_company do
      mapping = ExternalWorkforceIdentityMapping.find_by!(source_worker_id: "12")
      ExternalWorkforceIdentityMapping.where(id: mapping.id).update_all(login_link_status: "unverified",
        login_link_verified_by_user_id: nil, login_link_verified_at: nil)
    end

    result = carry(snapshot_id)

    expect(ledger("payroll_cutoff_acknowledgement").find { |row| row.source_id == "501" }).to have_attributes(
      disposition: "unresolved", reason_code: "login_link_unverified")
    expect(acks.map(&:user_id).compact).to be_empty
    expect(result[:counts]).to include("carried_acknowledgements" => 2)
  end

  describe "dark gate and authorization" do
    it "writes nothing in a preview and still reports exactly what a run would do" do
      before = state
      preview = carry(snapshot_id, mode: :preview)

      expect(preview).to include(dry_run: true, run_id: nil)
      expect(preview[:counts]).to include("carried_events" => 2, "carried_acknowledgements" => 3, "unresolved" => 2)
      expect(state).to eq(before)
      expect(in_company { ExternalWorkforceCutoffCarryRun.count }).to eq(0)
      expect(in_company { AuditLog.where(action: "external_workforce_history#cutoff_carry_executed").count }).to eq(0)

      executed = carry(snapshot_id)
      expect(executed[:run_id]).to be_present
      expect(executed[:counts]).to eq(preview[:counts])
      expect(executed[:manifest]).to eq(preview[:manifest])
    end

    it "is dark without the cutoff controls switch" do
      in_company do
        switch = CompanyModuleSwitch.where(company_id: company.id, key: Timekeeping::Cutoff::SWITCH_KEY).order(:id).last
        ModuleSwitch.turn_off!(company, Timekeeping::Cutoff::SWITCH_KEY, actor: org_admin, expected_id: switch.id, reason: "Pause")
      end

      expect { carry(snapshot_id) }.to raise_error(ExternalWorkforceHistory::Error) { |error| expect(error.code).to eq("module_switched_off") }
      expect(state.last).to eq(0)
    end

    it "refuses a snapshot that is not verified" do
      unverified = import_verified_snapshot!(records, key: "aire-cutoff-unverified", company: company, actor: org_admin, verify: false)

      expect { carry(unverified) }.to raise_error(ExternalWorkforceHistory::Error) { |error| expect(error.code).to eq("snapshot_not_verified") }
    end

    it "refuses a snapshot that is not this company's" do
      other = aire_demo_company(name: "Other Demo")

      expect do
        TenantScope.with_company(company.id) do
          described_class.new(company: company, snapshot_id: 999_999_999, authorize: ->(_locked) { org_admin }).execute
        end
      end.to raise_error(ExternalWorkforceHistory::Error) { |error| expect(error.code).to eq("snapshot_not_found") }
      expect(other).to be_persisted
    end

    it "writes an audit log with the snapshot, checksums and counts" do
      result = carry(snapshot_id)

      log = in_company { AuditLog.find_by!(action: "external_workforce_history#cutoff_carry_executed") }
      expect(log).to have_attributes(user_id: org_admin.id, company_id: company.id, record_type: "ExternalWorkforceCutoffCarryRun",
        record_id: result[:run_id], event_category: "configuration")
      expect(log.metadata).to include("snapshot_id" => snapshot_id, "snapshot_key" => "aire-cutoff-2026-12-16",
        "input_sha256" => result[:input_sha256])
      expect(log.metadata["bundle_sha256"]).to match(/\A\h{64}\z/)
      expect(log.metadata["counts"]).to include("carried_events" => 2, "carried_acknowledgements" => 3, "unresolved" => 2)
    end

    it "sends no reminder, notice or email while carrying history" do
      ActionMailer::Base.deliveries.clear
      expect(Timekeeping::CutoffApprovalReminders).not_to receive(:new)
      expect(Timekeeping::CutoffApprovalReminders).not_to receive(:call_due)

      expect { carry(snapshot_id) }.not_to change { ActionMailer::Base.deliveries.size }
      expect(in_company { TimekeepingCutoffReminderDelivery.count }).to eq(0)
    end
  end

  describe "reruns" do
    it "produces no duplicates and leaves history, state and acknowledgments unchanged" do
      carry(snapshot_id)
      after_first = state

      second = carry(snapshot_id)

      expect(state.first(3)).to eq(after_first.first(3))
      expect(state.last).to eq(after_first.last)
      expect(second[:counts]).to include("carried_events" => 0, "carried_acknowledgements" => 0, "unchanged" => 6, "unresolved" => 2)
      expect(in_company { ExternalWorkforceCutoffCarryRun.count }).to eq(2)
      expect(in_company { ExternalWorkforceCutoffCarryRecord.pluck(:attempts) }).to include(2)
    end

    it "carries only the new records of a refreshed snapshot and keeps everything already carried" do
      carry(snapshot_id)
      before_events = events.map(&:id)
      before_ack_ids = acks.map(&:id)
      later_ack = bundle_record("payroll_cutoff_acknowledgement", aire_cutoff_ack(506, period_id: 301, user_id: 12, publication: 401,
        stage: "24h", created_at: "2026-12-11T09:00:00+10:00"))
      refreshed = import_verified_snapshot!(aire_cutoff_records(extra: [ later_ack ]), key: "aire-cutoff-refresh", company: company, actor: org_admin)

      result = carry(refreshed)

      expect(result[:counts]).to include("carried_events" => 0, "carried_acknowledgements" => 1)
      expect(events.map(&:id)).to eq(before_events)
      expect(acks.map(&:id)).to include(*before_ack_ids)
      expect(acks.size).to eq(before_ack_ids.size + 1)
      expect(acks.last).to have_attributes(user_id: manager.id, surface: "staff", notice_version: 1)
      expect(ledger.map(&:source_id).tally.values.max).to eq(1)
    end

    it "retries an unresolved actor once an operator maps them, and nothing else changes" do
      carry(snapshot_id)
      in_company do
        ben = create(:employee, company: company, department: nil, first_name: "Ben", last_name: "Santos")
        mapping = ExternalWorkforceIdentityMapping.find_by!(source_worker_id: "13")
        mapper.record_disposition!(company: company, mapping_id: mapping.id, disposition: "matched", employee_id: ben.id, reason: "Same person",
          lock_version: mapping.lock_version, authorize: ->(_locked) { org_admin })
      end

      result = carry(snapshot_id)

      expect(result[:counts]).to include("carried_acknowledgements" => 1, "unresolved" => 1, "carried_events" => 0)
      row = ledger("payroll_cutoff_acknowledgement").find { |entry| entry.source_id == "504" }
      expect(row).to have_attributes(disposition: "carried", attempts: 2)
      expect(events.size).to eq(2)
    end

    it "never overwrites a native change or acknowledgment made after the migration" do
      carry(snapshot_id)
      native_at = guam.local(2026, 12, 17, 22)
      in_company do
        row = TimekeepingCutoff.sole
        row.update!(override_cutoff_at: native_at, notice_version: 3)
        TimekeepingCutoffEvent.create!(company_id: company.id, timekeeping_cutoff: row, pay_period: pay_period, actor_user: org_admin,
          action: "change", previous_cutoff_at: guam.local(2026, 12, 17, 21), cutoff_at: native_at, policy_cutoff_at: policy_cutoff,
          reason: "Native change after migration", request_id: SecureRandom.uuid, notice_version: 3)
        TimekeepingCutoffAcknowledgement.create!(company_id: company.id, pay_period: pay_period, notice_version: 3, cutoff_at: native_at,
          stage: "24h", user: manager, surface: "staff", acknowledged_at: Time.current)
      end
      later_change = bundle_record("payroll_calendar_period_revision", aire_calendar_revision(404, period_id: 301, version: 4,
        cutoff_at: "2026-12-17T23:00:00+10:00",
        override: aire_override(action: "change", previous: "2026-12-17T21:00:00+10:00", set_at: "2026-12-16T12:00:00+10:00",
          name: "Ben Santos", system: "aire_services", role: "owner")))
      refreshed = import_verified_snapshot!(aire_cutoff_records(extra: [ later_change ]), key: "aire-cutoff-late", company: company, actor: org_admin)

      result = carry(refreshed)

      expect(result[:counts]).to include("carried_events" => 0, "skipped" => 1)
      expect(ledger("payroll_calendar_period_revision").find { |row| row.source_id == "404" }).to have_attributes(
        disposition: "skipped", reason_code: "native_change_exists")
      row = in_company { TimekeepingCutoff.sole }
      expect(row).to have_attributes(notice_version: 3, override_cutoff_at: native_at)
      expect(events.last).to have_attributes(reason: "Native change after migration", notice_version: 3, actor_user_id: org_admin.id)
      expect(events.size).to eq(3)
      expect(acks.find { |ack| ack.notice_version == 3 }).to have_attributes(user_id: manager.id)
    end

    it "treats an acknowledgment already made natively as already carried, never a second one" do
      carry(snapshot_id)
      native = acks.find { |ack| ack.user_id == manager.id }
      native_id = native.id

      second = import_verified_snapshot!(aire_cutoff_records(extra: [
        bundle_record("payroll_cutoff_acknowledgement", aire_cutoff_ack(507, period_id: 301, user_id: 12, publication: 402, stage: "24h",
          created_at: "2026-12-16T23:59:00+10:00"))
      ]), key: "aire-cutoff-dup", company: company, actor: org_admin)

      result = carry(second)

      expect(result[:counts]).to include("carried_acknowledgements" => 0, "acknowledgements_already_native" => 1)
      expect(acks.count { |ack| ack.user_id == manager.id }).to eq(1)
      expect(acks.find { |ack| ack.user_id == manager.id }.id).to eq(native_id)
      expect(ledger("payroll_cutoff_acknowledgement").find { |row| row.source_id == "507" }).to have_attributes(
        disposition: "carried", reason_code: "native_exists", native_id: native_id)
    end

    it "reports, and does not reprocess, a source record whose bytes changed after it was carried" do
      carry(snapshot_id)
      altered = aire_cutoff_records.map do |record|
        next record unless record["source_id"] == "401"

        bundle_record("payroll_calendar_period_revision", record["payload"].merge("updated_at" => "2026-12-17T19:00:00+10:00"))
      end
      refreshed = import_verified_snapshot!(altered, key: "aire-cutoff-changed", company: company, actor: org_admin)

      result = carry(refreshed)

      expect(result[:counts]).to include("conflicts" => 1, "carried_events" => 0)
      expect(result[:manifest]["items"]["conflicts"].first).to include("source_id" => "401", "reason_code" => "source_changed")
      expect(events.first.cutoff_at).to eq(guam.local(2026, 12, 17, 20))
    end
  end

  describe "pay periods Payroll cannot match" do
    it "records every record of an unmatched AIRE period as unresolved and writes no native row" do
      stray = aire_cutoff_records.map do |record|
        next record unless record["source_id"] == "301" && record["record_type"] == "payroll_calendar_period"

        bundle_record("payroll_calendar_period", aire_calendar_period(301, pay_date: "2026-12-25"))
      end
      stray_snapshot = import_verified_snapshot!(stray, key: "aire-cutoff-stray", company: company, actor: org_admin)

      result = carry(stray_snapshot)

      expect(result[:counts]).to include("carried_events" => 0, "carried_acknowledgements" => 0, "unresolved" => 8)
      expect(ledger.map(&:reason_code).uniq).to eq([ "unmapped_period" ])
      expect(state.first(3)).to eq([ [], 0, 0 ])
    end
  end

  describe "AIRE's real revision rows" do
    it "skips a revision whose payload column is not an object or has no cutoff, by name, and carries the rest" do
      broken = aire_cutoff_records.map do |record|
        next record unless record["record_type"] == "payroll_calendar_period_revision"

        row = record["payload"]
        case record["source_id"]
        when "401" then bundle_record("payroll_calendar_period_revision", row.merge("payload" => nil))
        when "403" then bundle_record("payroll_calendar_period_revision", row.merge("payload" => row["payload"].except("cutoff_at")))
        else record
        end
      end
      snapshot = import_verified_snapshot!(broken, key: "aire-cutoff-broken", company: company, actor: org_admin)

      result = carry(snapshot)

      expect(ledger("payroll_calendar_period_revision").map { |row| [ row.source_id, row.disposition, row.reason_code ] }).to eq(
        [ %w[401 skipped source_incomplete], %w[402 carried carried], %w[403 skipped source_incomplete] ]
      )
      expect(result[:counts]).to include("carried_events" => 1, "skipped" => 2)
      expect(events.map(&:notice_version)).to eq([ 1 ])
    end
  end

  describe "an override republished by AIRE, then reset to policy" do
    let(:override_402) do
      aire_override(action: "change", previous: "2026-12-17T20:00:00+10:00", set_at: "2026-12-12T15:30:00+10:00",
        reason: "Payroll cutoff moved for staffing", name: "Ben Santos", system: "aire_services", role: "owner")
    end
    let(:republish) do
      bundle_record("payroll_calendar_period_revision", aire_calendar_revision(405, period_id: 301, version: 4,
        cutoff_at: "2026-12-17T21:00:00+10:00", override: override_402, published_at: "2026-12-13T10:00:00+10:00"))
    end
    let(:reset) do
      bundle_record("payroll_calendar_period_revision", aire_calendar_revision(406, period_id: 301, version: 5,
        cutoff_at: "2026-12-17T17:00:00+10:00", published_at: "2026-12-14T09:00:00+10:00"))
    end
    let(:policy_republish) do
      bundle_record("payroll_calendar_period_revision", aire_calendar_revision(407, period_id: 301, version: 6,
        cutoff_at: "2026-12-17T17:00:00+10:00", published_at: "2026-12-15T09:00:00+10:00"))
    end

    def ack(id, user_id, publication, stage, at)
      bundle_record("payroll_cutoff_acknowledgement", aire_cutoff_ack(id, period_id: 301, user_id: user_id, publication: publication,
        stage: stage, created_at: at))
    end

    it "does not carry a republish of the same override_id as a second change, but still places its acknowledgments" do
      snapshot = import_verified_snapshot!(aire_cutoff_records(extra: [ republish, ack(508, 12, 405, "4h", "2026-12-16T23:00:00+10:00") ]),
        key: "aire-cutoff-republish", company: company, actor: org_admin)

      result = carry(snapshot)

      expect(result[:counts]).to include("carried_events" => 2, "skipped" => 2, "carried_acknowledgements" => 4)
      expect(events.size).to eq(2)
      expect(in_company { TimekeepingCutoff.sole.notice_version }).to eq(2)
      expect(ledger("payroll_calendar_period_revision").find { |row| row.source_id == "405" }).to have_attributes(
        disposition: "skipped", reason_code: "not_a_cutoff_change", notice_version: 2, pay_period_id: pay_period.id)
      republished_ack = acks.find { |native| native.user_id == manager.id && native.stage == "4h" }
      expect(republished_ack).to have_attributes(notice_version: 2, cutoff_at: guam.local(2026, 12, 17, 21), surface: "staff")
      expect(ledger("payroll_cutoff_acknowledgement").find { |row| row.source_id == "508" }).to have_attributes(
        disposition: "carried", notice_version: 2)

      rerun = carry(snapshot)
      expect(rerun[:counts]).to include("carried_events" => 0, "carried_acknowledgements" => 0)
      expect(events.size).to eq(2)
    end

    it "carries AIRE's return to the policy cutoff as a traceable reset, so the effective cutoff matches AIRE" do
      records = aire_cutoff_records(extra: [
        republish, reset, policy_republish,
        ack(509, 11, 406, "4h", "2026-12-16T23:50:00+10:00"), ack(510, 12, 407, "4h", "2026-12-16T23:55:00+10:00")
      ])
      snapshot = import_verified_snapshot!(records, key: "aire-cutoff-reset", company: company, actor: org_admin)

      result = carry(snapshot)

      expect(result[:counts]).to include("carried_events" => 3, "skipped" => 3, "carried_acknowledgements" => 5)
      expect(events.size).to eq(3)
      expect(events.last).to have_attributes(
        action: "reset", notice_version: 3, previous_cutoff_at: guam.local(2026, 12, 17, 21), cutoff_at: policy_cutoff,
        policy_cutoff_at: policy_cutoff, created_at: Time.iso8601("2026-12-14T09:00:00+10:00"), actor_user_id: nil,
        external_actor_label: "AIRE calendar (no actor recorded)"
      )
      expect(events.last.reason).to include("reset to the pay schedule's policy cutoff", "schedule version 5")
      expect(in_company { TimekeepingCutoff.sole }).to have_attributes(cutoff_source: "policy", override_cutoff_at: nil, notice_version: 3)
      resolved = in_company { Timekeeping::Cutoff.active(company) }
      expect(resolved).to have_attributes(cutoff_at: policy_cutoff, notice_version: 3, source: "policy")
      expect(ledger("payroll_calendar_period_revision").map { |row| [ row.source_id, row.disposition, row.reason_code, row.notice_version ] }).to eq(
        [ [ "401", "carried", "carried", 1 ], [ "402", "carried", "carried", 2 ], [ "403", "skipped", "not_a_cutoff_change", 0 ],
          [ "405", "skipped", "not_a_cutoff_change", 2 ], [ "406", "carried", "carried", 3 ], [ "407", "skipped", "not_a_cutoff_change", 3 ] ]
      )
      # Acknowledgments of the reset and of the later policy republish land on the reset notice.
      in_company do
        expect(Timekeeping::Cutoff.acknowledged?(resolved, "4h", employee: worker)).to be(true)
        expect(Timekeeping::Cutoff.acknowledged?(resolved, "4h", user: manager)).to be(true)
        expect(Timekeeping::Cutoff.acknowledged?(resolved, "24h", user: manager)).to be(false)
      end
      expect(acks.select { |native| native.notice_version == 3 }.map(&:cutoff_at).uniq).to eq([ policy_cutoff ])
    end

    it "carries an override made after a reset as a new change on top of it" do
      relock = bundle_record("payroll_calendar_period_revision", aire_calendar_revision(408, period_id: 301, version: 7,
        cutoff_at: "2026-12-17T20:30:00+10:00",
        override: aire_override(action: "lock_now", previous: aire_policy_cutoff, set_at: "2026-12-16T20:00:00+10:00", reason: "Lock early")))
      snapshot = import_verified_snapshot!(aire_cutoff_records(extra: [ reset, relock ]), key: "aire-cutoff-relock", company: company, actor: org_admin)

      carry(snapshot)

      expect(events.map { |event| [ event.notice_version, event.action ] }).to eq([ [ 1, "change" ], [ 2, "change" ], [ 3, "reset" ], [ 4, "lock_now" ] ])
      expect(events.last).to have_attributes(previous_cutoff_at: policy_cutoff, cutoff_at: guam.local(2026, 12, 17, 20, 30), reason: "Lock early")
      expect(in_company { TimekeepingCutoff.sole }).to have_attributes(cutoff_source: "override", notice_version: 4,
        override_cutoff_at: guam.local(2026, 12, 17, 20, 30))
    end

    it "carries a reopened lock as a change, instead of skipping the revision as incomplete" do
      reopened = bundle_record("payroll_calendar_period_revision", aire_calendar_revision(408, period_id: 301, version: 7,
        cutoff_at: "2026-12-17T20:30:00+10:00",
        override: aire_override(action: "reopen", previous: aire_policy_cutoff, set_at: "2026-12-16T20:00:00+10:00",
          reason: "Give managers time to approve shifts")))
      snapshot = import_verified_snapshot!(aire_cutoff_records(extra: [ reset, reopened ]), key: "aire-cutoff-reopen", company: company, actor: org_admin)

      carry(snapshot)

      expect(ledger("payroll_calendar_period_revision").map(&:reason_code)).not_to include("source_incomplete")
      expect(events.last).to have_attributes(action: "change", notice_version: 4, previous_cutoff_at: policy_cutoff,
        cutoff_at: guam.local(2026, 12, 17, 20, 30), reason: "Lock reopened: Give managers time to approve shifts")
      expect(in_company { TimekeepingCutoff.sole }).to have_attributes(cutoff_source: "override", notice_version: 4,
        override_cutoff_at: guam.local(2026, 12, 17, 20, 30))
    end

    it "leaves an acknowledgment unresolved when AIRE's cutoff matches no native notice" do
      mismatched = aire_cutoff_records.map do |record|
        next record unless record["record_type"] == "payroll_calendar_period_revision" && record["source_id"] == "403"

        bundle_record("payroll_calendar_period_revision", aire_calendar_revision(403, period_id: 301, version: 1, cutoff_at: "2026-12-17T16:00:00+10:00"))
      end
      snapshot = import_verified_snapshot!(mismatched + [ ack(511, 11, 403, "24h", "2026-12-10T08:00:00+10:00") ],
        key: "aire-cutoff-mismatch", company: company, actor: org_admin)

      carry(snapshot)

      expect(ledger("payroll_cutoff_acknowledgement").find { |row| row.source_id == "511" }).to have_attributes(
        disposition: "unresolved", reason_code: "notice_mismatch")
      expect(acks.size).to eq(3)
    end
  end

  describe "revisions arriving from more than one snapshot" do
    let(:workers) { aire_cutoff_records.first(3) }
    let(:period) { bundle_record("payroll_calendar_period", aire_calendar_period(301)) }
    # AIRE schedule version 3: the cutoff moved to 8 PM.
    let(:older_revision) do
      bundle_record("payroll_calendar_period_revision", aire_calendar_revision(601, period_id: 301, version: 3,
        cutoff_at: "2026-12-17T20:00:00+10:00",
        override: aire_override(action: "change", previous: aire_policy_cutoff, set_at: "2026-12-10T09:00:00+10:00")))
    end
    # AIRE schedule version 5: the cutoff moved to 9 PM.
    let(:newer_revision) do
      bundle_record("payroll_calendar_period_revision", aire_calendar_revision(605, period_id: 301, version: 5,
        cutoff_at: "2026-12-17T21:00:00+10:00",
        override: aire_override(action: "change", previous: aire_policy_cutoff, set_at: "2026-12-12T15:30:00+10:00",
          reason: "Payroll cutoff moved for staffing", name: "Ben Santos", system: "aire_services", role: "owner")))
    end

    def snapshot_of(key, *revisions)
      import_verified_snapshot!(workers + [ period ] + revisions, key: key, company: company, actor: org_admin)
    end

    def cutoff_row
      in_company { TimekeepingCutoff.sole }
    end

    it "carries an older revision and then a newer one from a later snapshot, in order" do
      carry(snapshot_of("aire-cutoff-older", older_revision))
      expect(cutoff_row).to have_attributes(notice_version: 1, override_cutoff_at: guam.local(2026, 12, 17, 20))

      result = carry(snapshot_of("aire-cutoff-newer", older_revision, newer_revision))

      expect(result[:counts]).to include("carried_events" => 1, "unchanged" => 1, "skipped" => 0)
      expect(events.map { |event| [ event.notice_version, event.cutoff_at ] }).to eq(
        [ [ 1, guam.local(2026, 12, 17, 20) ], [ 2, guam.local(2026, 12, 17, 21) ] ]
      )
      expect(cutoff_row).to have_attributes(cutoff_source: "override", notice_version: 2, override_cutoff_at: guam.local(2026, 12, 17, 21))
    end

    it "never lets an older snapshot's unseen revision replace or regress a newer revision already carried" do
      carry(snapshot_of("aire-cutoff-newer-first", newer_revision))
      before = [ cutoff_row.attributes, events.map(&:attributes) ]
      expect(cutoff_row).to have_attributes(notice_version: 1, override_cutoff_at: guam.local(2026, 12, 17, 21))

      result = carry(snapshot_of("aire-cutoff-older-later", older_revision))

      expect(result[:counts]).to include("carried_events" => 0, "skipped" => 1)
      expect([ cutoff_row.attributes, events.map(&:attributes) ]).to eq(before)
      expect(in_company { Timekeeping::Cutoff.active(company) }).to have_attributes(
        cutoff_at: guam.local(2026, 12, 17, 21), notice_version: 1, source: "override")
      superseded = ledger("payroll_calendar_period_revision").find { |row| row.source_id == "601" }
      expect(superseded).to have_attributes(disposition: "skipped", reason_code: "superseded_revision", pay_period_id: pay_period.id,
        native_type: nil, native_id: nil)
      expect(superseded.reason_detail).to include("schedule version 5").and include("schedule version 3")

      rerun = carry(snapshot_of("aire-cutoff-older-again", older_revision))
      expect(rerun[:counts]).to include("carried_events" => 0, "unchanged" => 1)
      expect(events.size).to eq(1)
    end

    it "keeps a superseded policy publication and its acknowledgment out of every native notice on rerun" do
      carry(snapshot_of("aire-cutoff-newer-first", newer_revision))
      # AIRE version 3 was a policy publication: replayed on its own it would map to notice 0 and the policy cutoff.
      policy_revision = bundle_record("payroll_calendar_period_revision", aire_calendar_revision(602, period_id: 301, version: 3,
        cutoff_at: aire_policy_cutoff, published_at: "2026-12-10T09:00:00+10:00"))
      late_ack = bundle_record("payroll_cutoff_acknowledgement", aire_cutoff_ack(611, period_id: 301, user_id: 11, publication: 602,
        stage: "24h", created_at: "2026-12-11T08:00:00+10:00"))
      snapshot = import_verified_snapshot!(workers + [ period, policy_revision, late_ack ], key: "aire-cutoff-superseded-policy",
        company: company, actor: org_admin)

      first = carry(snapshot)
      after_first = [ cutoff_row.attributes, events.map(&:attributes), ledger.map(&:attributes) ]

      expect(first[:counts]).to include("carried_events" => 0, "carried_acknowledgements" => 0, "skipped" => 1, "unresolved" => 1)
      expect(ledger("payroll_calendar_period_revision").find { |row| row.source_id == "602" }).to have_attributes(
        disposition: "skipped", reason_code: "superseded_revision", notice_version: nil)

      2.times do
        rerun = carry(snapshot)

        expect(rerun[:counts]).to include("carried_events" => 0, "carried_acknowledgements" => 0, "unchanged" => 1, "unresolved" => 1)
        expect(ledger("payroll_cutoff_acknowledgement").find { |row| row.source_id == "611" }).to have_attributes(
          disposition: "unresolved", reason_code: "notice_not_carried")
        expect(ledger("payroll_calendar_period_revision").find { |row| row.source_id == "602" }).to have_attributes(
          disposition: "skipped", reason_code: "superseded_revision", notice_version: nil)
        expect(acks).to be_empty
        expect([ cutoff_row.attributes, events.map(&:attributes) ]).to eq(after_first.first(2))
      end
      expect(in_company { Timekeeping::Cutoff.active(company) }).to have_attributes(
        cutoff_at: guam.local(2026, 12, 17, 21), notice_version: 1, source: "override")
    end

    it "does not place an acknowledgment of a superseded revision on any native notice" do
      carry(snapshot_of("aire-cutoff-newer-first", newer_revision))
      late_ack = bundle_record("payroll_cutoff_acknowledgement", aire_cutoff_ack(610, period_id: 301, user_id: 11, publication: 601,
        stage: "24h", created_at: "2026-12-11T08:00:00+10:00"))
      snapshot = import_verified_snapshot!(workers + [ period, older_revision, late_ack ], key: "aire-cutoff-older-ack", company: company, actor: org_admin)

      carry(snapshot)

      expect(ledger("payroll_cutoff_acknowledgement").find { |row| row.source_id == "610" }).to have_attributes(
        disposition: "unresolved", reason_code: "notice_not_carried")
      expect(acks).to be_empty
    end
  end

  describe "acknowledgment publication versions" do
    def ack(id, user_id, publication, stage, at, version)
      bundle_record("payroll_cutoff_acknowledgement", aire_cutoff_ack(id, period_id: 301, user_id: user_id, publication: publication,
        stage: stage, created_at: at, publication_version: version))
    end

    def carry_extra(key, *extra, mutate_period: nil)
      records = aire_cutoff_records(extra: extra).map do |record|
        next record unless mutate_period && record["record_type"] == "payroll_calendar_period"

        bundle_record("payroll_calendar_period", mutate_period.call(record["payload"]))
      end
      carry(import_verified_snapshot!(records, key: key, company: company, actor: org_admin))
    end

    def row(source_id)
      ledger("payroll_cutoff_acknowledgement").find { |entry| entry.source_id == source_id }
    end

    it "carries an acknowledgment of the current publication at the period's current version, and not one at a stale version" do
      carry_extra("aire-cutoff-versions",
        ack(520, 12, 402, "4h", "2026-12-17T00:10:00+10:00", 1),
        ack(521, 11, 402, "4h", "2026-12-17T00:12:00+10:00", 0))

      expect(row("520")).to have_attributes(disposition: "carried", notice_version: 2)
      expect(row("521")).to have_attributes(disposition: "unresolved", reason_code: "publication_version_mismatch")
      expect(row("521").reason_detail).to include("version 0").and include("current version is 1")
      resolved = in_company { Timekeeping::Cutoff.active(company) }
      in_company do
        expect(Timekeeping::Cutoff.acknowledged?(resolved, "4h", user: manager)).to be(true)
        expect(Timekeeping::Cutoff.acknowledged?(resolved, "4h", employee: worker)).to be(false)
      end
    end

    it "refuses an acknowledgment from a version newer than the period's, and retries it from a refreshed snapshot" do
      carry_extra("aire-cutoff-ahead", ack(522, 11, 402, "4h", "2026-12-17T00:12:00+10:00", 2))
      expect(row("522")).to have_attributes(disposition: "unresolved", reason_code: "publication_version_mismatch")

      carry_extra("aire-cutoff-ahead-refreshed", ack(522, 11, 402, "4h", "2026-12-17T00:12:00+10:00", 2),
        mutate_period: ->(payload) { aire_calendar_period(301, publication: 402, lock_version: 2).merge(payload.slice("created_at")) })

      expect(row("522")).to have_attributes(disposition: "carried", attempts: 2)
    end

    it "leaves an acknowledgment of the current publication unresolved when the period row carries no lock_version" do
      carry_extra("aire-cutoff-no-version", ack(523, 11, 402, "4h", "2026-12-17T00:12:00+10:00", 1),
        mutate_period: ->(payload) { payload.except("lock_version") })

      expect(row("523")).to have_attributes(disposition: "unresolved", reason_code: "publication_version_mismatch")
      expect(row("523").reason_detail).to include("not in the snapshot")
    end

    it "still places an acknowledgment of an earlier publication on its own notice, whatever version AIRE recorded" do
      carry_extra("aire-cutoff-earlier", ack(524, 12, 401, "4h", "2026-12-11T09:00:00+10:00", 0))

      expect(row("524")).to have_attributes(disposition: "carried", notice_version: 1)
    end
  end

  describe "who an acknowledgment belongs to" do
    it "leaves a manager's acknowledgment unresolved when no active Payroll sign-in is linked to them" do
      in_company { EmployeeAccountLink.where(employee_id: manager_employee.id).update_all(status: "revoked") }

      carry(snapshot_id)

      expect(ledger("payroll_cutoff_acknowledgement").find { |row| row.source_id == "501" }).to have_attributes(
        disposition: "unresolved", reason_code: "no_staff_login")
      expect(acks.map(&:user_id).compact).to be_empty
    end

    it "never turns an employee's acknowledgment into a manager's, whatever sign-in the employee has" do
      carry(snapshot_id)

      worker_acks = acks.select { |native| native.employee_id == worker.id }
      expect(worker_acks.map(&:surface).uniq).to eq([ "kiosk" ])
      expect(acks.select { |native| native.user_id == manager.id }.map(&:surface).uniq).to eq([ "staff" ])
    end
  end

  describe "a working manager who also clocks in at the kiosk" do
    let(:records) { aire_cutoff_records(dual_role: true) }

    def native_for_manager
      acks.select { |native| native.user_id == manager.id || native.employee_id == manager_employee.id }
        .map { |native| [ native.notice_version, native.user_id, native.employee_id, native.surface ] }
    end

    it "carries their one AIRE acknowledgment to both the manager view and the kiosk" do
      result = carry(snapshot_id)

      expect(result[:counts]).to include("carried_acknowledgements" => 4, "unresolved" => 2)
      expect(native_for_manager).to contain_exactly([ 2, manager.id, nil, "staff" ], [ 2, nil, manager_employee.id, "kiosk" ])
      expect(ledger("payroll_cutoff_acknowledgement").find { |row| row.source_id == "501" }).to have_attributes(
        disposition: "carried", reason_code: "carried", native_type: "TimekeepingCutoffAcknowledgement", notice_version: 2)
      expect(ledger("payroll_cutoff_acknowledgement").find { |row| row.source_id == "501" }.reason_detail).to include("surfaces=staff,kiosk")
      resolved = in_company { Timekeeping::Cutoff.active(company) }
      in_company do
        expect(Timekeeping::Cutoff.acknowledged?(resolved, "24h", user: manager)).to be(true)
        expect(Timekeeping::Cutoff.acknowledged?(resolved, "24h", employee: manager_employee)).to be(true)
      end
    end

    it "carries the surface it can, keeps the record open, and adds the missing one on retry without repeating the first" do
      in_company do
        mapping = ExternalWorkforceIdentityMapping.find_by!(source_worker_id: "12")
        ExternalWorkforceIdentityMapping.where(id: mapping.id).update_all(login_link_status: "unverified",
          login_link_verified_by_user_id: nil, login_link_verified_at: nil)
      end

      first = carry(snapshot_id)

      expect(first[:counts]).to include("carried_acknowledgements" => 3, "unresolved" => 3)
      expect(native_for_manager).to eq([ [ 2, nil, manager_employee.id, "kiosk" ] ])
      pending = ledger("payroll_cutoff_acknowledgement").find { |row| row.source_id == "501" }
      expect(pending).to have_attributes(disposition: "unresolved", reason_code: "login_link_unverified", native_id: nil)
      expect(pending.reason_detail).to include("Carried so far: kiosk")

      in_company do
        mapping = ExternalWorkforceIdentityMapping.find_by!(source_worker_id: "12")
        mapper.record_login_link!(company: company, mapping_id: mapping.id, status: "verified", note: "Confirmed", lock_version: mapping.lock_version,
          authorize: ->(_locked) { org_admin })
      end
      second = carry(snapshot_id)

      expect(second[:counts]).to include("carried_acknowledgements" => 1, "acknowledgements_already_native" => 1)
      expect(native_for_manager).to contain_exactly([ 2, manager.id, nil, "staff" ], [ 2, nil, manager_employee.id, "kiosk" ])
      expect(ledger("payroll_cutoff_acknowledgement").find { |row| row.source_id == "501" }).to have_attributes(
        disposition: "carried", reason_code: "carried", attempts: 2)
      expect(acks.size).to eq(4)
    end
  end

  describe "a native change made while the carry waits for the pay period's cutoff row" do
    it "is seen and never merged: nothing is carried on top of it" do
      allow(TimekeepingCutoff).to receive(:create_or_find_by!).and_wrap_original do |original, *args, &block|
        row = original.call(*args, &block)
        # The operator's change commits right after the carry found no row.
        TimekeepingCutoff.where(id: row.id).update_all(cutoff_source: "override", override_cutoff_at: guam.local(2026, 12, 17, 22), notice_version: 1)
        TimekeepingCutoffEvent.create!(company_id: company.id, timekeeping_cutoff_id: row.id, pay_period: pay_period, actor_user: org_admin,
          action: "change", previous_cutoff_at: policy_cutoff, cutoff_at: guam.local(2026, 12, 17, 22), policy_cutoff_at: policy_cutoff,
          reason: "Native change", request_id: SecureRandom.uuid, notice_version: 1)
        row
      end

      result = carry(snapshot_id)

      expect(result[:counts]).to include("carried_events" => 0)
      expect(ledger("payroll_calendar_period_revision").select { |row| %w[401 402].include?(row.source_id) }.map(&:reason_code)).to eq(
        %w[native_change_exists native_change_exists]
      )
      expect(events.map { |event| [ event.reason, event.notice_version ] }).to eq([ [ "Native change", 1 ] ])
      expect(in_company { TimekeepingCutoff.sole }).to have_attributes(notice_version: 1, override_cutoff_at: guam.local(2026, 12, 17, 22))
    end
  end

  it "does not touch another company's cutoff rows" do
    other = aire_demo_company(name: "Neighbour Demo", organization: organization)
    other_period = create(:pay_period, company: other, start_date: Date.new(2026, 12, 1), end_date: Date.new(2026, 12, 15),
      pay_date: Date.new(2026, 12, 20))

    carry(snapshot_id)

    expect(TenantScope.with_company(other.id) { TimekeepingCutoff.where(pay_period_id: other_period.id).count }).to eq(0)
    expect(TenantScope.with_company(other.id) { ExternalWorkforceCutoffCarryRecord.where(company_id: other.id).count }).to eq(0)
  end
end
