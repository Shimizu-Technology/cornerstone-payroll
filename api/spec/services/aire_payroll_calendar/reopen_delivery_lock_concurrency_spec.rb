# frozen_string_literal: true

require "rails_helper"
require "timeout"

# A reopen's delivery locks the pay period, then the source, and holds both
# across the PUT. A preview (persist_preview!) or late-hours run locks the
# source and then inserts a row whose foreign key to the pay period takes FOR
# KEY SHARE on it. Delivery takes NO KEY UPDATE, which lets that FOR KEY SHARE
# through, so the two queue on the source lock and never deadlock.
RSpec.describe "Reopen delivery and source writers", :postgres_concurrency do
  self.use_transactional_tests = false

  let!(:organization) { create(:organization) }
  let!(:company) { create(:company, organization: organization) }
  let!(:source) { create(:time_tracking_source, company: company, source_type: "aire_services") }
  let!(:period) { create(:pay_period, company: company) }
  let!(:calendar) { create(:aire_payroll_calendar_period, company: company, time_tracking_source: source, pay_period: period) }
  let!(:publication) do
    create(:aire_payroll_calendar_publication, aire_payroll_calendar_period: calendar, next_delivery_attempt_at: now) do |record|
      record.payload = record.payload.merge("cutoff_override" => {
        "action" => "reopen", "override_id" => SecureRandom.uuid, "supersedes_payroll_batch_id" => "AIRE-PAY-OLD-0001"
      })
      record.payload_checksum = TimeTracking::CanonicalPayload.checksum(record.payload)
    end
  end
  let(:now) { Time.zone.local(2026, 10, 10) }

  after do
    TimeTrackingImport.where(pay_period_id: period.id).delete_all
    AirePayrollCalendarPublication.where(aire_payroll_calendar_period_id: calendar.id).delete_all
    AirePayrollCalendarPeriod.where(id: calendar.id).delete_all
    TimeTrackingSource.where(id: source.id).delete_all
    PayPeriod.where(id: period.id).delete_all
    with_audit_log_owner_escape_hatch { AuditLog.where(company_id: company.id).delete_all }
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

  # The real preview write: source lock, fence check, then the import insert.
  def persist_preview!
    service = TimeTracking::BatchImportPreviewService.new(pay_period: PayPeriod.find(period.id), source: TimeTrackingSource.find(source.id))
    raw = { "batch_id" => "AIRE-PAY-NEW-0001", "export" => { "checksum" => "b" * 64 }, "schema_version" => "2.0",
            "cutoff_at" => "2026-10-18T17:00:00+10:00" }
    service.send(:persist_preview!, raw, {}, [])
  end

  # A client whose send waits for the test to release it, then is unavailable.
  def held_client(entered:, release:)
    client = Object.new
    client.define_singleton_method(:publish_payroll_calendar_period) do |**|
      entered << true
      release.pop(timeout: 10) || raise("Send not released")
      raise TimeTracking::Client::Error, "AIRE is unavailable"
    end
    client
  end

  def deliver(client, pids)
    Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |connection|
        pids << connection.select_value("SELECT pg_backend_pid()")
        AirePayrollCalendar::Delivery.new(publication_id: publication.id, now: now, client_factory: ->(*) { client }).call
      end
    end
  end

  def preview(pids)
    Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |connection|
        pids << connection.select_value("SELECT pg_backend_pid()")
        persist_preview!
      end
    end
  end

  it "lets a preview holding the source insert its import while delivery waits on the source, then delivers" do
    preview_holds_source = Queue.new
    continue_preview = Queue.new
    allow(Timekeeping::PeriodOwnershipFence).to receive(:require_external_writable!).and_wrap_original do |original, **kwargs|
      preview_holds_source << true
      continue_preview.pop(timeout: 10) || raise("Preview not released")
      original.call(**kwargs)
    end
    entered = Queue.new
    release = Queue.new
    release << true
    delivery_pids = Queue.new
    workers = []
    begin
      workers << preview(Queue.new)
      expect(preview_holds_source.pop(timeout: 10)).to be(true)
      # Delivery takes the pay period, then waits on the source the preview holds.
      workers << deliver(held_client(entered: entered, release: release), delivery_pids)
      wait_for_lock(delivery_pids.pop(timeout: 10) || raise("Delivery did not start"))
      # The preview's insert checks its foreign key to the pay period delivery holds.
      continue_preview << true
      import = Timeout.timeout(15) { workers.first.value }
      result = Timeout.timeout(15) { workers.last.value }

      expect(import).to be_persisted
      expect(import).to have_attributes(pay_period_id: period.id, status: "previewed")
      expect(entered.pop(timeout: 1)).to be(true)
      expect(result).to include(status: "failed")
      expect(result[:error]).to include("AIRE is unavailable")
      expect(result[:error]).not_to match(/deadlock/i)
    ensure
      continue_preview << true
      release << true
      workers.each { |worker| Timeout.timeout(15) { worker.join } }
    end
  end

  it "makes a preview wait for the reopen send to finish, then saves it" do
    entered = Queue.new
    release = Queue.new
    preview_pids = Queue.new
    workers = []
    begin
      workers << deliver(held_client(entered: entered, release: release), Queue.new)
      expect(entered.pop(timeout: 10)).to be(true)
      # Delivery holds the pay period and source across the send.
      workers << preview(preview_pids)
      wait_for_lock(preview_pids.pop(timeout: 10) || raise("Preview did not start"))
      expect(workers.last).to be_alive
      release << true
      result = Timeout.timeout(15) { workers.first.value }
      import = Timeout.timeout(15) { workers.last.value }

      expect(result).to include(status: "failed")
      expect(result[:error]).not_to match(/deadlock/i)
      expect(import).to be_persisted
      expect(publication.reload).to have_attributes(delivery_status: "failed", delivery_attempts: 1)
    ensure
      release << true
      workers.each { |worker| Timeout.timeout(15) { worker.join } }
    end
  end
end
