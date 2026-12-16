# frozen_string_literal: true

require "rails_helper"

# p3.16 (#889): a delayed external batch, finalizer, import preview or late
# receipt cannot claim a period native Payroll timekeeping owns, including a
# Payroll draft created before the handoff. The same actions stay available for
# periods before the boundary.
RSpec.describe "External time import writers under the period ownership fence" do
  include PeriodOwnershipFenceHelpers

  let(:company) { create(:company) }
  let(:owner) { create(:user, company: company, role: :org_admin, organization: company.organization) }
  let(:source) { create(:time_tracking_source, company: company, source_type: "aire_services", cutoff_enforcement_starts_on: Date.new(2026, 10, 1)) }
  let(:effective_on) { Date.new(2026, 10, 16) }
  let!(:legacy_period) do
    create(:pay_period, company: company, start_date: Date.new(2026, 10, 1), end_date: Date.new(2026, 10, 15), pay_date: Date.new(2026, 10, 31))
  end
  # A Payroll draft precreated before the handoff.
  let!(:native_period) do
    create(:pay_period, company: company, start_date: Date.new(2026, 10, 16), end_date: Date.new(2026, 10, 31), pay_date: Date.new(2026, 11, 15))
  end
  let!(:straddling_period) do
    create(:pay_period, company: company, start_date: Date.new(2026, 11, 1), end_date: Date.new(2026, 11, 15), pay_date: Date.new(2026, 11, 30))
  end

  def fence!(state: "native_active", on: effective_on)
    force_fence!(company, owner, state: state, generation: 1, effective_on: on)
  end

  # What a writer does once it is past the fence is not under test here; only
  # whether the fence is what stopped it.
  def outcome_of
    yield
    nil
  rescue StandardError => e
    e
  end

  def stopped_by_fence?(error)
    error.is_a?(Timekeeping::PeriodOwnershipFence::PeriodOwnedByNative) && error.code == "period_owned_by_native_timekeeping"
  end

  def import_for(period)
    @imports ||= {}
    @imports[period.id] ||= create(:time_tracking_import, :finalized_aire_batch, pay_period: period, time_tracking_source: source)
  end

  let(:writers) do
    {
      "import preview" => ->(period) { TimeTracking::ImportPreviewService.new(pay_period: period, source: source).call },
      "finalized batch preview" => ->(period) { TimeTracking::BatchImportPreviewService.new(pay_period: period, source: source).call },
      "import apply" => ->(period) { TimeTracking::ApplyImportService.new(import: import_for(period), mappings: [], applied_by: owner).call },
      "committed-import reconciliation" => lambda { |period|
        TimeTracking::ReconcileCommittedImportService.new(import: import_for(period), mappings: [], reconciled_by: owner,
          reconciliation_note: "Late receipt reconciliation").call
      },
      "exact-line correction" => lambda { |period|
        TimeTracking::ExactLineCorrectionService.new(import: import_for(period), source_user_id: "1", source_time_entry_id: "2",
          line_key: "a", actor: owner).preview
      },
      "late-hours claim" => lambda { |period|
        # Past authorization (the fence is checked after it), so the period is
        # the source's connected payroll.
        create(:aire_payroll_calendar_period, company: company, time_tracking_source: source, pay_period: period) unless period.aire_payroll_calendar_period
        TimeTracking::LateHoursRunService.new(pay_period: period, source: source, actor: owner)
          .create!(command_id: SecureRandom.uuid, cases: [ { "id" => SecureRandom.uuid, "version" => 1 } ], pay_date: (period.end_date + 15).iso8601, expected_version: 1)
      }
    }
  end

  before do
    allow_any_instance_of(TimeTrackingSource).to receive(:historical_reconciliation_complete?).and_return(true)
    allow(TimeTracking::Client).to receive(:for_payroll_actor).and_raise(TimeTracking::Client::Error.new("source offline", response_status: 503))
  end

  %w[activating_native native_active rolling_back_to_legacy].each do |state|
    context "while the fence is #{state}" do
      before { fence!(state: state) }

      it "refuses every external writer for a native-owned period, including a precreated draft" do
        writers.each do |name, writer|
          error = outcome_of { writer.call(native_period) }
          expect(stopped_by_fence?(error)).to be(true), "#{name} was not stopped by the fence: #{error.inspect}"
          expect(error.details).to include(ownership: "native", state: state, pay_period_id: native_period.id)
        end
      end

      it "leaves every named legacy-period action available for the prior period" do
        writers.each do |name, writer|
          error = outcome_of { writer.call(legacy_period) }
          expect(stopped_by_fence?(error)).to be(false), "#{name} was stopped for a legacy period"
        end
      end
    end
  end

  it "refuses every external writer for a period that spans the boundary (fail closed)" do
    fence!(on: Date.new(2026, 11, 8))
    writers.each do |name, writer|
      error = outcome_of { writer.call(straddling_period) }
      expect(stopped_by_fence?(error)).to be(true), "#{name} was not stopped for a boundary-spanning period"
      expect(error.details).to include(ownership: "boundary_overlap")
    end
  end

  it "does nothing for a company with no fence, or one still legacy_only" do
    writers.each do |name, writer|
      expect(stopped_by_fence?(outcome_of { writer.call(native_period) })).to be(false), "#{name} was stopped without a fence"
    end
    fence!(state: "legacy_only")
    writers.each do |name, writer|
      expect(stopped_by_fence?(outcome_of { writer.call(native_period) })).to be(false), "#{name} was stopped while legacy_only"
    end
  end

  # The checks in #call held no lock across the source fetch, so each write
  # re-checks inside its own transaction, where the fence row is taken FOR SHARE.
  describe "re-checks inside the write's own transaction" do
    before { fence! }

    it "refuses to save an import preview for a period the handoff closed meanwhile" do
      service = TimeTracking::ImportPreviewService.new(pay_period: native_period, source: source)
      expect { service.send(:save_preview_import!, lookup_attrs: {}, import_attrs: {}) }
        .to raise_error(Timekeeping::PeriodOwnershipFence::PeriodOwnedByNative)
      expect(TimeTrackingImport.where(pay_period_id: native_period.id)).to be_empty
    end

    it "refuses to persist a finalized batch preview for a period the handoff closed meanwhile" do
      raw = { "batch_id" => "AIRE-RECHECK-1", "schema_version" => "2.0", "cutoff_at" => "2026-11-01T07:00:00Z",
              "export" => { "checksum" => "a" * 64 } }
      service = TimeTracking::BatchImportPreviewService.new(pay_period: native_period, source: source)
      expect { service.send(:persist_preview!, raw, {}, []) }.to raise_error(Timekeeping::PeriodOwnershipFence::PeriodOwnedByNative)
      expect(TimeTrackingImport.where(pay_period_id: native_period.id)).to be_empty
    end

    it "refuses to confirm an exact-line correction once the handoff closed the period, after the User lock" do
      import = import_for(native_period)
      service = TimeTracking::ExactLineCorrectionService.new(import: import, source_user_id: "1", source_time_entry_id: "2",
        line_key: "a", actor: owner)
      # The check at the top of #confirm! saw an open period; only the one inside the lock sees it closed.
      checks = 0
      allow(service).to receive(:require_legacy_owned_period!).and_wrap_original do |original|
        (checks += 1) == 1 ? nil : original.call
      end
      allow(service).to receive(:verifier).and_return(
        instance_double(ActiveSupport::MessageVerifier, verified: { "import_id" => import.id, "actor_id" => owner.id,
          "identity" => %w[1 2 a], "proof_digest" => "p" })
      )
      allow(service).to receive(:fetch_remote_proof).and_return({ binding: "b" })

      expect { service.confirm!(preview_token: "token", reason: "Accounting correction reason", acknowledge_accounting_only: true) }
        .to raise_error(Timekeeping::PeriodOwnershipFence::PeriodOwnedByNative)
      expect(checks).to eq(2)
    end
  end

  it "does not touch another company's periods" do
    fence!
    other = create(:company)
    other_period = create(:pay_period, company: other, start_date: Date.new(2026, 10, 16), end_date: Date.new(2026, 10, 31), pay_date: Date.new(2026, 11, 15))
    other_source = create(:time_tracking_source, company: other, source_type: "aire_services", cutoff_enforcement_starts_on: Date.new(2026, 10, 1))
    error = outcome_of { TimeTracking::BatchImportPreviewService.new(pay_period: other_period, source: other_source).call }
    expect(stopped_by_fence?(error)).to be(false)
  end

  it "does not stop the payment and accounting actions that act on already-issued legacy periods" do
    fence!
    # Neither the financial correction nor payment attestation resolution claims a period for an external writer.
    expect(Timekeeping::PeriodOwnershipFence.external_block(pay_period: legacy_period)).to be_nil
    error = outcome_of { TimeTracking::FinancialCorrectionService.new(pay_period: native_period, actor: owner).preview }
    expect(stopped_by_fence?(error)).to be(false)
  end

  it "locks Organization then Company FOR SHARE before the pay period and fence in committed-import reconciliation" do
    fence!(state: "legacy_only")
    import_for(legacy_period) # fixture writes take their own locks; keep them out of the capture
    locks = []
    callback = lambda do |*, payload|
      sql = payload[:sql].to_s
      table = sql[/FROM "?(organizations|companies|pay_periods|timekeeping_period_ownership_fences)"? .*FOR (NO KEY UPDATE|KEY SHARE|SHARE|UPDATE)/m, 1]
      locks << [ table, sql[/FOR (NO KEY UPDATE|KEY SHARE|SHARE|UPDATE)/] ] if table
    end
    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      outcome_of { writers.fetch("committed-import reconciliation").call(legacy_period) }
    end

    expect(locks.first(4).map(&:first)).to eq(%w[organizations companies pay_periods timekeeping_period_ownership_fences])
    expect(locks.second).to eq([ "companies", "FOR SHARE" ])
  end
end
