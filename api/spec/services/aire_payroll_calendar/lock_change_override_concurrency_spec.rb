# frozen_string_literal: true

require "rails_helper"
require "timeout"

# POST reopen_lock and change_cutoff run LockReopen and CutoffChange inside
# AdminOverrideService.perform!, which locks the company, the acting user and
# the pay period before LockReopen takes the source. A preview
# (persist_preview!) and a late-hours run (LateHoursRunService#create!) lock the
# source first and then insert rows whose foreign keys take FOR KEY SHARE on
# those same rows (companies, pay_periods, users). The lock change passes
# row_lock: "FOR NO KEY UPDATE", so neither order deadlocks; with FOR UPDATE it
# would.
RSpec.describe "AIRE lock change override and source writers", :postgres_concurrency do
  self.use_transactional_tests = false

  let!(:organization) { create(:organization) }
  let!(:company) { create(:company, organization: organization) }
  let!(:admin) { create(:user, company: company, organization: organization, role: "org_admin") }
  let!(:source) { create(:time_tracking_source, company: company, source_type: "aire_services") }
  let!(:period) { create(:pay_period, company: company) }

  after do
    TimeTrackingLateHoursRun.where(company_id: company.id).delete_all
    TimeTrackingImport.where(time_tracking_source_id: source.id).delete_all
    TimeTrackingSource.where(id: source.id).delete_all
    PayPeriod.where(company_id: company.id).delete_all
    with_audit_log_owner_escape_hatch { AuditLog.where(company_id: company.id).delete_all }
    CompanyAssignment.where(company_id: company.id).delete_all
    User.where(id: admin.id).delete_all
    Company.where(id: company.id).delete_all
    Organization.where(id: organization.id).delete_all
  end

  def wait_for_lock(pid)
    Timeout.timeout(10) do
      until ApplicationRecord.connection.select_value("SELECT EXISTS (SELECT 1 FROM pg_locks WHERE pid = #{Integer(pid)} AND NOT granted)")
        sleep 0.01
      end
    end
  end

  # Runs on its own connection; returns the block's value, or the error it raised.
  def worker(pids)
    Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |connection|
        pids << connection.select_value("SELECT pg_backend_pid()")
        yield
      rescue StandardError => e
        e
      end
    end
  end

  # The controller's override, with the lock change's first lock inside it
  # (LockReopen and CutoffChange take the pay period again, then the source).
  def lock_change!(inside_source_lock: -> { })
    AdminOverrideService.perform!(company: Company.find(company.id), subject: PayPeriod.find(period.id), actor: admin,
      capability: :manage_time_tracking_lock, action: "aire_lock_reopen", reason: "Give managers more time to approve shifts",
      impersonated: false, client_managers: true, skip_record: ->(_) { true }, snapshot: -> { {} },
      row_lock: AirePayrollCalendar::Delivery::ROW_LOCK) do
      PayPeriod.lock(AirePayrollCalendar::Delivery::ROW_LOCK).find(period.id)
      TimeTrackingSource.lock(AirePayrollCalendar::Delivery::ROW_LOCK).find(source.id)
      inside_source_lock.call
      :changed
    end
  end

  # The real preview write: source lock, fence check, then the import insert.
  def persist_preview!(after_source_lock: -> { })
    allow(Timekeeping::PeriodOwnershipFence).to receive(:require_external_writable!).and_wrap_original do |original, **kwargs|
      after_source_lock.call
      original.call(**kwargs)
    end
    service = TimeTracking::BatchImportPreviewService.new(pay_period: PayPeriod.find(period.id), source: TimeTrackingSource.find(source.id))
    raw = { "batch_id" => "AIRE-PAY-NEW-0001", "export" => { "checksum" => "b" * 64 }, "schema_version" => "2.0",
            "cutoff_at" => "2026-10-18T17:00:00+10:00" }
    service.send(:persist_preview!, raw, {}, [])
  end

  # LateHoursRunService#create!'s writes: under the source lock (held across
  # its AIRE review call), an adjustment pay period and the run, whose foreign
  # keys reference the company, the origin pay period and the acting user.
  def create_late_hours!(after_source_lock: -> { })
    TimeTrackingSource.find(source.id).with_lock do
      after_source_lock.call
      adjustment = PayPeriod.create!(company_id: company.id, created_by_id: admin.id, start_date: period.start_date,
        end_date: period.end_date, pay_date: period.end_date + 9.days, run_purpose: "adjustment",
        run_purpose_source: "operator_selected", status: "draft", includes_base_salary: false, includes_recurring_items: false)
      TimeTrackingLateHoursRun.create!(company_id: company.id, time_tracking_source_id: source.id, origin_pay_period_id: period.id,
        adjustment_pay_period: adjustment, created_by_id: admin.id, command_id: SecureRandom.uuid, state: "pending",
        request_payload: {}, rate_snapshot: [], selection_snapshot: [])
    end
  end

  writers = {
    "a preview (persist_preview!)" => ->(spec, hook) { spec.persist_preview!(after_source_lock: hook) },
    "a late-hours run (LateHoursRunService#create!)" => ->(spec, hook) { spec.create_late_hours!(after_source_lock: hook) }
  }

  writers.each do |label, write|
    it "lets #{label} that holds the source insert while the lock change waits on the source, then changes the lock" do
      writer_holds_source = Queue.new
      continue_writer = Queue.new
      change_pids = Queue.new
      workers = []
      begin
        workers << worker(Queue.new) do
          write.call(self, -> { writer_holds_source << true; continue_writer.pop(timeout: 10) || raise("Writer not released") })
        end
        expect(writer_holds_source.pop(timeout: 10)).to be(true)
        # The override locks the company, user and pay period, then waits on the source.
        workers << worker(change_pids) { lock_change! }
        wait_for_lock(change_pids.pop(timeout: 10) || raise("Lock change did not start"))
        # The writer's inserts check their foreign keys to the rows the override holds.
        continue_writer << true
        written = Timeout.timeout(15) { workers.first.value }
        changed = Timeout.timeout(15) { workers.last.value }

        expect(written).not_to be_a(StandardError), -> { "writer failed: #{written.inspect}" }
        expect(written).to be_persisted
        expect(changed).to eq(:changed), -> { "lock change failed: #{changed.inspect}" }
      ensure
        continue_writer << true
        workers.each { |thread| Timeout.timeout(15) { thread.join } }
      end
    end

    it "makes #{label} wait for a lock change that holds the source, then saves it" do
      change_holds_source = Queue.new
      continue_change = Queue.new
      writer_pids = Queue.new
      workers = []
      begin
        workers << worker(Queue.new) do
          lock_change!(inside_source_lock: -> { change_holds_source << true; continue_change.pop(timeout: 10) || raise("Change not released") })
        end
        expect(change_holds_source.pop(timeout: 10)).to be(true)
        workers << worker(writer_pids) { write.call(self, -> { }) }
        wait_for_lock(writer_pids.pop(timeout: 10) || raise("Writer did not start"))
        continue_change << true
        changed = Timeout.timeout(15) { workers.first.value }
        written = Timeout.timeout(15) { workers.last.value }

        expect(changed).to eq(:changed), -> { "lock change failed: #{changed.inspect}" }
        expect(written).not_to be_a(StandardError), -> { "writer failed: #{written.inspect}" }
        expect(written).to be_persisted
      ensure
        continue_change << true
        workers.each { |thread| Timeout.timeout(15) { thread.join } }
      end
    end
  end
end
