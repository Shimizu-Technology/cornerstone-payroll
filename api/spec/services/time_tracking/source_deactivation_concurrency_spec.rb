# frozen_string_literal: true

require "rails_helper"
require "timeout"

RSpec.describe "Time tracking source deactivation", :postgres_concurrency, type: :service do
  self.use_transactional_tests = false
  let!(:verification_tables) { ensure_verified_test_tax_years(2024) }
  after { verification_tables.each(&:destroy!) }

  let!(:organization) { create(:organization) }
  let!(:company) { create(:company, organization: organization) }
  let!(:actor) { create(:user, company: company, organization: organization) }
  let!(:period) { create(:pay_period, company: company) }
  let!(:source) { create(:time_tracking_source, company: company, source_type: "aire_services") }
  let!(:import) { create(:time_tracking_import, :finalized_aire_batch, pay_period: period, time_tracking_source: source) }

  after do
    TimeTrackingImport.where(time_tracking_source: source).delete_all
    TimeTrackingSource.where(id: source.id).delete_all
    PayPeriod.where(id: period.id).delete_all
    with_audit_log_owner_escape_hatch { AuditLog.where(company_id: company.id).delete_all }
    User.where(id: actor.id).delete_all
    Company.where(id: company.id).delete_all
    Organization.where(id: organization.id).delete_all
  end

  [ :apply, :reconcile ].each do |operation|
    it "waits for deactivation to commit before rejecting #{operation} with a stale active source" do
      period.update!(status: "committed") if operation == :reconcile
      # Build the service before deactivation so its cached association is active.
      service = if operation == :apply
        TimeTracking::ApplyImportService.new(import: import, mappings: [], applied_by: actor)
      else
        TimeTracking::ReconcileCommittedImportService.new(
          import: import, mappings: [], reconciled_by: actor, reconciliation_note: "Reviewed saved payroll."
        )
      end
      error = during_source_deactivation(service)
      expect(error).to be_a(ArgumentError)
      expect(error.message).to eq("Time tracking source is inactive")
      expect(import.reload).to have_attributes(status: "previewed", applied_at: nil, reconciled_at: nil)
      expect(period.payroll_items).to be_empty
      expect(TimeTrackingEntryAllocation.where(time_tracking_import_id: import.id)).to be_empty
      expect(AirePayrollAcknowledgement.where(time_tracking_import_id: import.id)).to be_empty
    end
  end

  it "allows a preview to check its pay period foreign key while apply waits for the source" do
    service = TimeTracking::ApplyImportService.new(import: import, mappings: [], applied_by: actor)
    preview = nil
    error = during_source_deactivation(service) do
      ApplicationRecord.transaction(requires_new: true) do
        ApplicationRecord.connection.execute("SET LOCAL lock_timeout = '1s'")
        preview = create(:time_tracking_import, pay_period: period, time_tracking_source: source)
      end
    end

    expect(preview.reload.status).to eq("previewed")
    expect(error).to be_a(ArgumentError)
    expect(error.message).to eq("Time tracking source is inactive")
  end

  def during_source_deactivation(service)
    backend = Queue.new
    outcome = Queue.new
    worker = nil
    source.with_lock do
      source.update!(active: false)
      worker = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do |connection|
          backend << connection.raw_connection.backend_pid
          service.call
          outcome << :unexpected_success
        rescue StandardError => error
          outcome << error
        end
      end

      pid = backend.pop(timeout: 10) || raise(Timeout::Error, "Worker did not start")
      source_pid = ApplicationRecord.connection.raw_connection.backend_pid
      Timeout.timeout(10) do
        until ApplicationRecord.connection.select_value("SELECT #{Integer(source_pid)} = ANY(pg_blocking_pids(#{Integer(pid)}))")
          sleep 0.01
        end
      end
      expect(outcome).to be_empty
      yield if block_given?
    end
    outcome.pop(timeout: 10)
  ensure
    Timeout.timeout(10) { worker&.join }
  end
end
