# frozen_string_literal: true

require "rails_helper"

# p4.02 (#893): late legacy correction, cancellation and receipt across the
# cutover keep their prior-period scope, repeat and retry safely, cannot reopen
# the legacy clock and cannot pay twice. Dark: nothing calls the guard yet.
RSpec.describe Timekeeping::Cutover::LegacyContinuityGuard do
  let(:company) { create(:company) }
  let(:native_on) { Date.new(2026, 12, 21) }
  let(:guard) { described_class.new(company: company, native_effective_on: native_on) }
  let(:evidence) { Digest::SHA256.hexdigest("original evidence") }
  let(:ledger) { AuditLog.where(company_id: company.id, record_type: described_class::LEDGER_RECORD_TYPE) }

  def request_for(action: "correction", obligation: "legacy_obligation:alpha", key: "retry-key-0001", evidence: self.evidence,
    period_end: native_on - 1, period_start: nil)
    guard.build_request(action_type: action, target_obligation_key: obligation, period_start: period_start || period_end - 13,
      period_end: period_end, idempotency_key: key, evidence_sha256: evidence)
  end

  def refusal_code(&block)
    block.call
    nil
  rescue described_class::Refusal => refusal
    refusal.code
  end

  describe "#build_request" do
    it "accepts the three actions with an ISO date or a Date" do
      described_class::ACTION_TYPES.each do |action|
        built = guard.build_request(action_type: action, target_obligation_key: "legacy_obligation:alpha", period_start: "2026-12-01",
          period_end: Date.new(2026, 12, 14), idempotency_key: "retry-key-0001", evidence_sha256: evidence)
        expect(built.action_type).to eq(action)
        expect(built.period_start).to eq(Date.new(2026, 12, 1))
      end
    end

    it "refuses a malformed request with invalid_request" do
      valid = { action_type: "correction", target_obligation_key: "legacy_obligation:alpha", period_start: "2026-12-01",
                period_end: "2026-12-14", idempotency_key: "retry-key-0001", evidence_sha256: evidence }
      [
        { action_type: "void" }, { target_obligation_key: "no-colon" }, { target_obligation_key: "payroll_item:abc" },
        { idempotency_key: "short" }, { evidence_sha256: "ABC" }, { period_end: "2026-11-30" }, { period_start: "nope" }
      ].each do |change|
        expect(refusal_code { guard.build_request(**valid, **change) }).to eq("invalid_request"), change.inspect
      end
    end

    it "refuses a native_effective_on that is not a date" do
      expect { described_class.new(company: company, native_effective_on: "soon") }.to raise_error(described_class::Refusal)
    end
  end

  describe "prior-period scope" do
    it "allows every action for a period that ended before the boundary" do
      described_class::ACTION_TYPES.each do |action|
        decision = guard.evaluate(request_for(action: action))
        expect(decision).to have_attributes(allowed: true, verdict: :proceed, code: nil)
      end
    end

    it "refuses a period that ends on the boundary, spans it or comes after it, for every action" do
      described_class::ACTION_TYPES.each do |action|
        [ native_on, native_on + 6, native_on + 30 ].each do |period_end|
          decision = guard.evaluate(request_for(action: action, period_end: period_end))
          expect(decision).to have_attributes(allowed: false, code: "prior_period_scope_required")
        end
      end
    end

    it "refuses a boundary-spanning period when processing, and writes nothing" do
      expect { guard.process!(request_for(period_end: native_on + 3)) { { "ok" => true } } }
        .to raise_error(described_class::Refusal) { |error| expect(error.code).to eq("prior_period_scope_required") }
      expect(ledger).to be_empty
    end

    it "checks a known obligation's own pay period" do
      period = create(:pay_period, company: company, start_date: native_on - 7, end_date: native_on + 6, pay_date: native_on + 11)
      item = create(:payroll_item, company: company, employee: create(:employee, company: company), pay_period: period)
      spanning = request_for(obligation: "payroll_item:#{item.id}", period_start: period.start_date, period_end: period.end_date)
      expect(guard.evaluate(spanning).code).to eq("prior_period_scope_required")
    end
  end

  describe "known obligations" do
    let(:period) { create(:pay_period, company: company, start_date: native_on - 21, end_date: native_on - 8, pay_date: native_on - 3) }
    let(:item) { create(:payroll_item, company: company, employee: create(:employee, company: company), pay_period: period) }

    it "accepts a payroll item whose period matches" do
      request = request_for(obligation: "payroll_item:#{item.id}", period_start: period.start_date, period_end: period.end_date)
      expect(guard.evaluate(request)).to have_attributes(allowed: true, verdict: :proceed)
    end

    it "refuses a mismatched period" do
      request = request_for(obligation: "payroll_item:#{item.id}", period_start: period.start_date + 1, period_end: period.end_date)
      expect(guard.evaluate(request).code).to eq("obligation_period_mismatch")
    end

    it "refuses an item that is not in this company" do
      stranger = create(:company)
      other = create(:payroll_item, company: stranger, employee: create(:employee, company: stranger), pay_period: create(:pay_period, company: stranger))
      expect(guard.evaluate(request_for(obligation: "payroll_item:#{other.id}")).code).to eq("obligation_not_found")
      expect(guard.evaluate(request_for(obligation: "late_correction:999999999")).code).to eq("obligation_not_found")
    end

    it "blocks a correction for a late-correction plan that a committed payroll already paid" do
      disposition = instance_double(PayrollLateCorrectionDisposition, pay_period: period, delivered?: true)
      relation = double(includes: double(find_by: disposition))
      allow(PayrollLateCorrectionDisposition).to receive(:where).with(company_id: company.id).and_return(relation)
      correction = request_for(obligation: "late_correction:41", period_start: period.start_date, period_end: period.end_date)
      expect(guard.evaluate(correction).code).to eq("duplicate_payment_blocked")
      receipt = request_for(action: "receipt", obligation: "late_correction:41", period_start: period.start_date, period_end: period.end_date,
        key: "retry-key-0002")
      expect(guard.evaluate(receipt)).to have_attributes(allowed: true, verdict: :proceed)
    end
  end

  describe "#process!" do
    it "runs the work once and saves the original evidence and outcome" do
      runs = 0
      result = guard.process!(request_for) { runs += 1; { "paid_cents" => 12_345, "check" => "ref-1" } }
      expect(result).to have_attributes(status: :completed, outcome: { "paid_cents" => 12_345, "check" => "ref-1" }, evidence_sha256: evidence)
      expect(runs).to eq(1)
      expect(guard.ledger_summary("retry-key-0001")).to eq(started: 1, completed: 1)
      started, completed = ledger.oldest_first.to_a
      expect(started.metadata).to include("evidence_sha256" => evidence, "action_type" => "correction", "phase" => "started")
      expect(completed.metadata).to include("started_entry_id" => started.id, "outcome_sha256" => Digest::SHA256.hexdigest(JSON.generate(result.outcome)))
      expect(completed.actor_type).to eq("system_job")
    end

    it "returns the original outcome for an identical repeat without running the work or adding a row" do
      first = guard.process!(request_for) { { "paid_cents" => 100 } }
      rows = ledger.count
      repeat = guard.process!(request_for) { raise "must not run again" }
      expect(repeat).to have_attributes(status: :replayed, outcome: { "paid_cents" => 100 }, evidence_sha256: evidence,
        started_entry_id: first.started_entry_id, completed_entry_id: first.completed_entry_id)
      expect(ledger.count).to eq(rows)
    end

    it "resumes an interrupted run on the original start row without a second payment record" do
      expect { guard.process!(request_for) { raise IOError, "dropped" } }.to raise_error(IOError)
      expect(guard.ledger_summary("retry-key-0001")).to eq(started: 1, completed: 0)
      original = ledger.first

      result = guard.process!(request_for) { { "paid_cents" => 100 } }
      expect(result).to have_attributes(status: :resumed, started_entry_id: original.id)
      expect(guard.ledger_summary("retry-key-0001")).to eq(started: 1, completed: 1)
      expect(guard.process!(request_for) { raise "must not run again" }.status).to eq(:replayed)
    end

    it "refuses the same key with different evidence, action, obligation or period" do
      guard.process!(request_for) { { "ok" => true } }
      rows = ledger.count
      [
        { evidence: Digest::SHA256.hexdigest("different") },
        { action: "receipt" },
        { obligation: "legacy_obligation:beta" },
        { period_end: native_on - 2 }
      ].each do |change|
        code = refusal_code { guard.process!(request_for(**change)) { raise "must not run" } }
        expect(code).to eq("evidence_conflict"), change.inspect
      end
      expect(ledger.count).to eq(rows)
    end

    it "refuses the conflict for an interrupted run too, keeping its evidence" do
      expect { guard.process!(request_for) { raise IOError, "dropped" } }.to raise_error(IOError)
      conflicting = request_for(evidence: Digest::SHA256.hexdigest("different"))
      expect(guard.evaluate(conflicting).code).to eq("evidence_conflict")
      expect(ledger.first.metadata["evidence_sha256"]).to eq(evidence)
    end

    it "blocks a second live payment for the obligation, even from another key or an unfinished run" do
      guard.process!(request_for) { { "ok" => true } }
      second = request_for(key: "retry-key-0002", evidence: Digest::SHA256.hexdigest("second"))
      expect(refusal_code { guard.process!(second) { raise "must not run" } }).to eq("duplicate_payment_blocked")

      expect { guard.process!(request_for(obligation: "legacy_obligation:beta", key: "retry-key-0003")) { raise IOError, "dropped" } }.to raise_error(IOError)
      third = request_for(obligation: "legacy_obligation:beta", key: "retry-key-0004")
      expect(guard.evaluate(third).code).to eq("duplicate_payment_blocked")
    end

    it "allows one replacement after a completed cancellation, then blocks again" do
      guard.process!(request_for) { { "ok" => true } }
      guard.process!(request_for(action: "cancellation", key: "retry-key-0002")) { { "cancelled" => true } }
      guard.process!(request_for(action: "receipt", key: "retry-key-0003")) { { "received" => true } }
      replacement = guard.process!(request_for(key: "retry-key-0004")) { { "ok" => true } }
      expect(replacement.status).to eq(:completed)
      expect(guard.evaluate(request_for(key: "retry-key-0005")).code).to eq("duplicate_payment_blocked")
    end

    it "never blocks a cancellation or a receipt as a duplicate payment" do
      guard.process!(request_for) { { "ok" => true } }
      %w[cancellation receipt].each_with_index do |action, index|
        decision = guard.evaluate(request_for(action: action, key: "retry-key-010#{index}"))
        expect(decision).to have_attributes(allowed: true, verdict: :proceed)
      end
    end

    it "undoes the work and records no completion when it changes clock ownership" do
      calls = 0
      reopening = described_class.new(company: company, native_effective_on: native_on, clock_probe: ->(_company) { (calls += 1).to_s })
      undone = false
      code = refusal_code do
        reopening.process!(request_for) do
          create(:organization)
          undone = Organization.count
          { "ok" => true }
        end
      end
      expect(code).to eq("legacy_clock_reopen_forbidden")
      expect(undone).to be_positive
      expect(guard.ledger_summary("retry-key-0001")).to eq(started: 1, completed: 0)
      expect(Organization.count).to eq(undone - 1)
    end

    it "treats a real change to a clock switch, authorization or cutoff as a reopen" do
      before = described_class.clock_fingerprint(company)
      expect(described_class.clock_fingerprint(company)).to eq(before)
      period = create(:pay_period, company: company, start_date: native_on - 21, end_date: native_on - 8, pay_date: native_on - 3)
      TimekeepingCutoff.create!(company: company, pay_period: period, cutoff_source: "policy")
      expect(described_class.clock_fingerprint(company)).not_to eq(before)

      real = guard
      code = refusal_code do
        real.process!(request_for) { TimekeepingCutoff.where(company_id: company.id).update_all(notice_version: 7); { "ok" => true } }
      end
      expect(code).to eq("legacy_clock_reopen_forbidden")
      expect(TimekeepingCutoff.where(company_id: company.id).pick(:notice_version)).to eq(0)
    end

    it "requires a Hash outcome and a small one" do
      expect { guard.process!(request_for) { "paid" } }.to raise_error(ArgumentError)
      expect(refusal_code { guard.process!(request_for(obligation: "legacy_obligation:gamma", key: "retry-key-0009")) { { "blob" => "x" * 5000 } } }).to eq("invalid_request")
    end

    it "needs a block, and refuses a view-only support session" do
      expect { guard.process!(request_for) }.to raise_error(ArgumentError)
      allow(Current).to receive(:view_as_grant).and_return(Object.new)
      expect { guard.process!(request_for) { {} } }.to raise_error(ActiveRecord::ReadOnlyError)
    end

    it "keeps one company's ledger apart from another's" do
      guard.process!(request_for) { { "ok" => true } }
      other = described_class.new(company: create(:company), native_effective_on: native_on)
      expect(other.evaluate(request_for(evidence: Digest::SHA256.hexdigest("x")))).to have_attributes(allowed: true, verdict: :proceed)
    end

    it "accepts a plain Hash for the request" do
      result = guard.process!(action_type: "receipt", target_obligation_key: "legacy_obligation:alpha", period_start: "2026-12-01",
        period_end: "2026-12-14", idempotency_key: "retry-key-0001", evidence_sha256: evidence) { { "received" => true } }
      expect(result.status).to eq(:completed)
    end
  end

  describe "#evaluate" do
    it "never writes" do
      expect { guard.evaluate(request_for) }.not_to(change { AuditLog.count })
      expect { guard.evaluate(request_for(period_end: native_on)) }.not_to(change { AuditLog.count })
    end

    it "returns a refusal, not an exception, for a malformed request" do
      expect(guard.evaluate(action_type: "void")).to have_attributes(allowed: false, code: "invalid_request")
    end
  end

  describe "#rehearse" do
    it "proves every property and persists and sends nothing" do
      before = AuditLog.where(company_id: company.id).count
      report = guard.rehearse

      expect(report["passed"]).to be(true), report["checks"].reject { |check| check["passed"] }.inspect
      expect(report["checks"].map { |check| check["key"] }).to eq(%w[
        correction_prior_period identical_repeat_returns_original interrupted_retry_resumes_original conflicting_retry_refused
        cancellation_and_receipt_prior_period duplicate_payment_refused prior_period_scope_enforced legacy_clock_not_reopened
        rollback_isolation
      ])
      isolation = report["checks"].last["detail"]
      expect(isolation).to include("rolled_back" => true, "persisted_changes" => [], "clean" => true)
      expect(isolation["outbound"]).to eq("mail" => 0, "jobs" => 0, "transport" => 0)
      expect(AuditLog.where(company_id: company.id).count).to eq(before)
      expect(ledger).to be_empty
    end

    it "is deterministic apart from record IDs" do
      strip = ->(report) { report["checks"].map { |check| check.slice("key", "passed") } }
      expect(strip.call(guard.rehearse)).to eq(strip.call(guard.rehearse))
    end

    it "carries no names, addresses or amounts" do
      json = JSON.generate(guard.rehearse)
      expect(json).not_to include(company.name)
      expect(json).not_to include(company.email)
    end
  end

  describe "Isolation" do
    let(:isolation) { described_class::Isolation }

    it "rolls the block's writes back and reports a clean proof" do
      created = nil
      _, proof = isolation.run(company) { created = create(:organization); nil }
      expect(created).to be_present
      expect(Organization.exists?(created.id)).to be(false)
      expect(proof).to include("clean" => true, "persisted_changes" => [])
    end

    it "counts an enqueued job or mail and marks the proof unclean" do
      _, proof = isolation.run(company) do
        ActiveSupport::Notifications.instrument("enqueue.active_job") { nil }
        ActiveSupport::Notifications.instrument("deliver.action_mailer") { nil }
      end
      expect(proof["outbound"]).to eq("mail" => 1, "jobs" => 1, "transport" => 0)
      expect(proof["clean"]).to be(false)
    end

    it "refuses the portal email transport while running, and only then" do
      expect do
        isolation.run(company) { PortalNotifications::Transport.deliver({ to: "x" }, idempotency_key: "k") }
      end.to raise_error(isolation::OutboundAttempt)
      expect(Thread.current[isolation::THREAD_KEY]).to be_nil
    end

    it "snapshots a count and highest ID for each watched table of this company only" do
      stranger = create(:company)
      create(:payroll_item, company: stranger, employee: create(:employee, company: stranger), pay_period: create(:pay_period, company: stranger))
      snapshot = isolation.snapshot(company)
      expect(snapshot.keys).to eq(isolation::WATCHED_TABLES)
      expect(snapshot["payroll_items"]).to eq([ 0, 0 ])
    end
  end
end
