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

  it "records an explicit disposition for an unmapped actor and a notice that matches nothing, and attaches nothing to the wrong person" do
    result = carry(snapshot_id)

    expect(result[:counts]).to include("unresolved" => 2, "unmapped_actors" => 1)
    unresolved = ledger("payroll_cutoff_acknowledgement").select(&:unresolved?)
    expect(unresolved.map { |row| [ row.source_id, row.reason_code ] }).to eq([ %w[504 unmapped_actor], %w[505 notice_mismatch] ])
    expect(unresolved.first.reason_detail).to include("AIRE user 13 is unmatched, not matched to an employee")
    expect(result[:manifest]["items"]["unresolved"].map { |item| item.slice("source_id", "reason_code") }).to contain_exactly(
      { "source_id" => "504", "reason_code" => "unmapped_actor" }, { "source_id" => "505", "reason_code" => "notice_mismatch" }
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

  it "carries a resolved actor on a change as a Payroll user and keeps an unresolved one's own name" do
    changer = create(:user, role: :manager, organization: organization, company: company, name: "Marge Changer")
    in_company { CompanyAssignment.create!(user: changer, company: company, granted_by: org_admin) }
    in_company do
      EmployeeAccountLink.where(employee_id: manager_employee.id).update_all(user_id: changer.id)
    end
    changed_records = aire_cutoff_records.map do |record|
      next record unless record["source_id"] == "402"

      payload = record["payload"].merge("actor_user_id" => 12)
      bundle_record("payroll_calendar_period_revision", payload)
    end
    second = import_verified_snapshot!(changed_records, key: "aire-cutoff-actor", company: company, actor: org_admin)

    carry(second)

    expect(events.last).to have_attributes(actor_user_id: changer.id, external_actor_label: nil, notice_version: 2)
    expect(events.first).to have_attributes(actor_user_id: nil, external_actor_label: "Chels (org_admin, Payroll)")
  end

  describe "dark gate and authorization" do
    it "writes nothing in a preview and still reports exactly what a run would do" do
      before = state
      preview = carry(snapshot_id, mode: :preview)

      expect(preview).to include(dry_run: true)
      expect(preview[:counts]).to include("carried_events" => 2, "carried_acknowledgements" => 3, "unresolved" => 2)
      expect(state).to eq(before)
      expect(in_company { ExternalWorkforceCutoffCarryRun.count }).to eq(0)
      expect(in_company { AuditLog.where(action: "external_workforce_history#cutoff_carry_executed").count }).to eq(0)

      executed = carry(snapshot_id)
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
      later_ack = bundle_record("payroll_cutoff_acknowledgement", aire_cutoff_ack(506, period_id: 301, user_id: 12, surface: "manager",
        stage: "24h", cutoff_at: "2026-12-17T20:00:00+10:00", acknowledged_at: "2026-12-11T09:00:00+10:00"))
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
        bundle_record("payroll_cutoff_acknowledgement", aire_cutoff_ack(507, period_id: 301, user_id: 12, surface: "manager", stage: "24h",
          cutoff_at: "2026-12-17T21:00:00+10:00", acknowledged_at: "2026-12-16T23:59:00+10:00"))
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

        bundle_record("payroll_calendar_period_revision", record["payload"].merge("cutoff_at" => "2026-12-17T19:00:00+10:00"))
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

  it "does not touch another company's cutoff rows" do
    other = aire_demo_company(name: "Neighbour Demo", organization: organization)
    other_period = create(:pay_period, company: other, start_date: Date.new(2026, 12, 1), end_date: Date.new(2026, 12, 15),
      pay_date: Date.new(2026, 12, 20))

    carry(snapshot_id)

    expect(TenantScope.with_company(other.id) { TimekeepingCutoff.where(pay_period_id: other_period.id).count }).to eq(0)
    expect(TenantScope.with_company(other.id) { ExternalWorkforceCutoffCarryRecord.where(company_id: other.id).count }).to eq(0)
  end
end
