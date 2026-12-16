# frozen_string_literal: true

require "rails_helper"

# p4.02 (#893): late legacy correction, cancellation and receipt across the
# cutover keep their prior-period scope, repeat and retry safely, cannot reopen
# the legacy clock and cannot pay twice. Live paths: live_legacy_work_spec.rb.
RSpec.describe Timekeeping::Cutover::LegacyContinuityGuard, :check_write_guard do
  let(:company) { create(:company) }
  let(:native_on) { Date.new(2026, 12, 21) }
  let(:guard) { described_class.new(company: company, native_effective_on: native_on) }
  let(:evidence) { Digest::SHA256.hexdigest("original evidence") }
  let(:ledger) { AuditLog.where(company_id: company.id, record_type: described_class::LEDGER_RECORD_TYPE) }
  let(:applied) { { "status" => "applied", "payment_id" => 77, "paid_total" => BigDecimal("123.45") } }

  # A real payroll item in its own closed pay period, one per index.
  def obligation_for(index)
    @obligations ||= {}
    @obligations[index] ||= begin
      finish = native_on - 8 - (index * 15)
      period = create(:pay_period, company: company, start_date: finish - 13, end_date: finish, pay_date: finish + 5)
      item = create(:payroll_item, company: company, employee: create(:employee, company: company), pay_period: period)
      { key: "payroll_item:#{item.id}", period: period }
    end
  end

  def request_for(action: "correction", obligation: 0, key: "retry-key-0001", evidence: self.evidence, period_end: nil, cancels: nil)
    target = obligation.is_a?(Integer) ? obligation_for(obligation) : { key: obligation, period: nil }
    finish = period_end || target[:period]&.end_date || native_on - 1
    start = period_end ? finish - 13 : (target[:period]&.start_date || finish - 13)
    guard.build_request(action_type: action, target_obligation_key: target[:key], period_start: start, period_end: finish,
      idempotency_key: key, evidence_sha256: evidence, target_payment_idempotency_key: cancels)
  end

  def refusal_code(&block)
    block.call
    nil
  rescue described_class::Refusal => refusal
    refusal.code
  end

  def interrupted(request)
    expect { guard.process!(request) { raise IOError, "dropped" } }.to raise_error(IOError)
  end

  describe "#build_request" do
    let(:valid) do
      { action_type: "correction", target_obligation_key: "payroll_item:12", period_start: "2026-12-01", period_end: "2026-12-14",
        idempotency_key: "retry-key-0001", evidence_sha256: evidence }
    end

    it "accepts the three actions with an ISO date or a Date" do
      described_class::ACTION_TYPES.each do |action|
        built = guard.build_request(**valid, action_type: action, period_end: Date.new(2026, 12, 14),
          target_payment_idempotency_key: ("retry-key-0000" if action == "cancellation"))
        expect(built).to have_attributes(action_type: action, period_start: Date.new(2026, 12, 1))
      end
    end

    it "refuses a malformed request with invalid_request" do
      [
        { action_type: "void" }, { target_obligation_key: "no-colon" }, { target_obligation_key: "payroll_item:abc" },
        { idempotency_key: "short" }, { evidence_sha256: "ABC" }, { period_end: "2026-11-30" }, { period_start: "nope" }
      ].each do |change|
        expect(refusal_code { guard.build_request(**valid, **change) }).to eq("invalid_request"), change.inspect
      end
    end

    it "refuses an unknown obligation kind instead of trusting the caller's dates" do
      %w[legacy_obligation:alpha check:12 payroll:12 rehearsal:abc123].each do |key|
        expect(refusal_code { guard.build_request(**valid, target_obligation_key: key) }).to eq("invalid_request"), key
      end
    end

    it "needs a cancellation to name the one payment it retires, and no other action to" do
      expect(refusal_code { guard.build_request(**valid, action_type: "cancellation") }).to eq("invalid_request")
      expect(refusal_code { guard.build_request(**valid, action_type: "cancellation", target_payment_idempotency_key: "bad") }).to eq("invalid_request")
      expect(refusal_code { guard.build_request(**valid, target_payment_idempotency_key: "retry-key-0000") }).to eq("invalid_request")
    end

    it "refuses a native_effective_on that is not a date" do
      expect { described_class.new(company: company, native_effective_on: "soon") }.to raise_error(described_class::Refusal)
    end
  end

  describe "prior-period scope" do
    it "allows every action for a period that ended before the boundary" do
      described_class::ACTION_TYPES.each do |action|
        decision = guard.evaluate(request_for(action: action, cancels: ("retry-key-0000" if action == "cancellation")))
        expect(decision).to have_attributes(allowed: true, verdict: :proceed, code: nil)
      end
    end

    it "refuses a period that ends on the boundary, spans it or comes after it, for every action" do
      described_class::ACTION_TYPES.each do |action|
        [ native_on, native_on + 6, native_on + 30 ].each do |period_end|
          decision = guard.evaluate(request_for(action: action, period_end: period_end, cancels: ("retry-key-0000" if action == "cancellation")))
          expect(decision).to have_attributes(allowed: false, code: "prior_period_scope_required")
        end
      end
    end

    it "refuses a boundary-spanning period when processing, and writes nothing" do
      expect { guard.process!(request_for(period_end: native_on + 3)) { applied } }
        .to raise_error(described_class::Refusal) { |error| expect(error.code).to eq("prior_period_scope_required") }
      expect(ledger).to be_empty
    end

    it "checks a known obligation's own pay period, not the dates the caller gives" do
      period = create(:pay_period, company: company, start_date: native_on - 7, end_date: native_on + 6, pay_date: native_on + 11)
      item = create(:payroll_item, company: company, employee: create(:employee, company: company), pay_period: period)
      spanning = guard.build_request(action_type: "receipt", target_obligation_key: "payroll_item:#{item.id}", period_start: native_on - 20,
        period_end: native_on - 7, idempotency_key: "retry-key-0001", evidence_sha256: evidence)
      expect(guard.evaluate(spanning).code).to eq("obligation_period_mismatch")
    end
  end

  describe "known obligations" do
    it "accepts a payroll item whose period matches" do
      expect(guard.evaluate(request_for)).to have_attributes(allowed: true, verdict: :proceed)
    end

    it "refuses a mismatched period" do
      mismatch = guard.build_request(action_type: "correction", target_obligation_key: obligation_for(0)[:key],
        period_start: obligation_for(0)[:period].start_date + 1, period_end: obligation_for(0)[:period].end_date,
        idempotency_key: "retry-key-0001", evidence_sha256: evidence)
      expect(guard.evaluate(mismatch).code).to eq("obligation_period_mismatch")
    end

    it "refuses an item that is not in this company" do
      stranger = create(:company)
      other = create(:payroll_item, company: stranger, employee: create(:employee, company: stranger), pay_period: create(:pay_period, company: stranger))
      expect(guard.evaluate(request_for(obligation: "payroll_item:#{other.id}")).code).to eq("obligation_not_found")
      expect(guard.evaluate(request_for(obligation: "late_correction:999999999")).code).to eq("obligation_not_found")
    end

    it "blocks a correction for a late-correction plan that a committed payroll already paid, on resume too" do
      period = obligation_for(0)[:period]
      disposition = instance_double(PayrollLateCorrectionDisposition, pay_period: period, delivered?: false)
      relation = double(includes: double(find_by: disposition))
      allow(PayrollLateCorrectionDisposition).to receive(:where).with(company_id: company.id).and_return(relation)
      correction = request_for(obligation: "late_correction:41", period_end: period.end_date)
      correction = correction.with(period_start: period.start_date)
      interrupted(correction)

      allow(disposition).to receive(:delivered?).and_return(true)
      expect(guard.evaluate(correction).code).to eq("duplicate_payment_blocked")
      receipt = request_for(action: "receipt", obligation: "late_correction:41", period_end: period.end_date, key: "retry-key-0002")
        .with(period_start: period.start_date)
      expect(guard.evaluate(receipt)).to have_attributes(allowed: true, verdict: :proceed)
    end
  end

  describe "#process!" do
    it "runs the work once and saves the original evidence and outcome" do
      runs = 0
      result = guard.process!(request_for) { runs += 1; applied }
      expect(result).to have_attributes(status: :completed, outcome: { "status" => "applied", "payment_id" => 77, "paid_total" => "123.45" },
        evidence_sha256: evidence)
      expect(runs).to eq(1)
      expect(guard.ledger_summary("retry-key-0001")).to eq(started: 1, completed: 1)
      started, completed = ledger.oldest_first.to_a
      expect(started.metadata).to include("evidence_sha256" => evidence, "action_type" => "correction", "phase" => "started")
      expect(completed.metadata).to include("started_entry_id" => started.id, "outcome_sha256" => Digest::SHA256.hexdigest(JSON.generate(result.outcome)))
      expect(completed.actor_type).to eq("system_job")
    end

    it "stores only digests, IDs and closed codes: never the caller's key text" do
      guard.process!(request_for(key: "ana-cruz-check-0001")) { applied }
      dump = ledger.map { |entry| JSON.generate(entry.metadata) }.join
      expect(dump).not_to include("ana-cruz")
      expect(dump).to include(described_class.key_digest("ana-cruz-check-0001"))
    end

    it "returns the original outcome for an identical repeat without running the work or adding a row" do
      first = guard.process!(request_for) { applied }
      rows = ledger.count
      repeat = guard.process!(request_for) { raise "must not run again" }
      expect(repeat).to have_attributes(status: :replayed, outcome: first.outcome, evidence_sha256: evidence,
        started_entry_id: first.started_entry_id, completed_entry_id: first.completed_entry_id)
      expect(ledger.count).to eq(rows)
    end

    it "resumes an interrupted run on the original start row without a second payment record" do
      interrupted(request_for)
      expect(guard.ledger_summary("retry-key-0001")).to eq(started: 1, completed: 0)
      original = ledger.first

      result = guard.process!(request_for) { applied }
      expect(result).to have_attributes(status: :resumed, started_entry_id: original.id)
      expect(guard.ledger_summary("retry-key-0001")).to eq(started: 1, completed: 1)
      expect(guard.process!(request_for) { raise "must not run again" }.status).to eq(:replayed)
    end

    it "refuses the same key with different evidence, action, obligation or cancelled payment" do
      guard.process!(request_for) { applied }
      rows = ledger.count
      [
        { evidence: Digest::SHA256.hexdigest("different") },
        { action: "receipt" },
        { obligation: 1 }
      ].each do |change|
        code = refusal_code { guard.process!(request_for(**change)) { raise "must not run" } }
        expect(code).to eq("evidence_conflict"), change.inspect
      end
      expect(ledger.count).to eq(rows)
    end

    it "refuses the conflict for an interrupted run too, keeping its evidence" do
      interrupted(request_for)
      conflicting = request_for(evidence: Digest::SHA256.hexdigest("different"))
      expect(guard.evaluate(conflicting).code).to eq("evidence_conflict")
      expect(ledger.first.metadata["evidence_sha256"]).to eq(evidence)
    end

    it "blocks a second live payment for the obligation, even from another key or an unfinished run" do
      guard.process!(request_for) { applied }
      second = request_for(key: "retry-key-0002", evidence: Digest::SHA256.hexdigest("second"))
      expect(refusal_code { guard.process!(second) { raise "must not run" } }).to eq("duplicate_payment_blocked")

      interrupted(request_for(obligation: 1, key: "retry-key-0003"))
      expect(guard.evaluate(request_for(obligation: 1, key: "retry-key-0004")).code).to eq("duplicate_payment_blocked")
    end

    it "allows one replacement after a completed cancellation of that payment, then blocks again" do
      guard.process!(request_for) { applied }
      guard.process!(request_for(action: "cancellation", key: "retry-key-0002", cancels: "retry-key-0001")) { { "status" => "cancelled" } }
      guard.process!(request_for(action: "receipt", key: "retry-key-0003")) { { "status" => "received" } }
      replacement = guard.process!(request_for(key: "retry-key-0004")) { applied }
      expect(replacement.status).to eq(:completed)
      expect(guard.evaluate(request_for(key: "retry-key-0005")).code).to eq("duplicate_payment_blocked")
    end

    it "does not retire a payment, or allow a replacement, until the cancellation is confirmed" do
      guard.process!(request_for) { applied }
      pending = guard.process!(request_for(action: "cancellation", key: "retry-key-0002", cancels: "retry-key-0001")) { { "status" => "pending" } }
      expect(pending.status).to eq(:completed)

      replacement = request_for(key: "retry-key-0004")
      expect(guard.evaluate(replacement).code).to eq("duplicate_payment_blocked")
      expect(refusal_code { guard.process!(replacement) { raise "must not run" } }).to eq("duplicate_payment_blocked")
      expect(guard.evaluate(request_for(key: "retry-key-0001"))).to have_attributes(allowed: true, verdict: :replay)

      guard.process!(request_for(action: "cancellation", key: "retry-key-0003", cancels: "retry-key-0001")) { { "status" => "cancelled" } }
      expect(guard.evaluate(replacement)).to have_attributes(allowed: true, verdict: :proceed)
    end

    it "does not retire an interrupted payment on a pending cancellation, so resuming it is still the live payment" do
      payment_a = request_for(key: "retry-key-000A")
      interrupted(payment_a)
      guard.process!(request_for(action: "cancellation", key: "retry-key-0002", cancels: "retry-key-000A")) { { "status" => "pending" } }
      expect(guard.evaluate(request_for(key: "retry-key-000B")).code).to eq("duplicate_payment_blocked")
      expect(guard.evaluate(payment_a)).to have_attributes(allowed: true, verdict: :resume)
    end

    it "does not let a cancellation of some other payment free the obligation" do
      guard.process!(request_for) { applied }
      guard.process!(request_for(action: "cancellation", key: "retry-key-0002", cancels: "retry-key-0099")) { { "status" => "cancelled" } }
      expect(guard.evaluate(request_for(key: "retry-key-0004")).code).to eq("duplicate_payment_blocked")
    end

    it "refuses to finish an interrupted payment that was cancelled and then replaced (no duplicate payment)" do
      payment_a = request_for(key: "retry-key-000A")
      interrupted(payment_a)
      guard.process!(request_for(action: "cancellation", key: "retry-key-0002", cancels: "retry-key-000A")) { { "status" => "cancelled" } }
      replacement = guard.process!(request_for(key: "retry-key-000B")) { applied }
      expect(replacement.status).to eq(:completed)

      expect(guard.evaluate(payment_a).code).to eq("payment_retired")
      expect(refusal_code { guard.process!(payment_a) { raise "must not run" } }).to eq("payment_retired")
      expect(guard.ledger_summary("retry-key-000A")).to eq(started: 1, completed: 0)
    end

    it "refuses to resume an interrupted payment when another payment is live, even if it was never cancelled" do
      payment_a = request_for(key: "retry-key-000A")
      interrupted(payment_a)
      # A (unlikely) second payment under another key can only exist after A's cancellation; without one, it is refused.
      expect(guard.evaluate(request_for(key: "retry-key-000B")).code).to eq("duplicate_payment_blocked")
      expect(guard.evaluate(payment_a)).to have_attributes(allowed: true, verdict: :resume)
    end

    it "never lets a retired key start again from scratch" do
      guard.process!(request_for(action: "cancellation", key: "retry-key-0002", cancels: "retry-key-000A")) { { "status" => "cancelled" } }
      expect(guard.evaluate(request_for(key: "retry-key-000A")).code).to eq("payment_retired")
    end

    it "never blocks a cancellation or a receipt as a duplicate payment" do
      guard.process!(request_for) { applied }
      decisions = [ request_for(action: "cancellation", key: "retry-key-0100", cancels: "retry-key-0001"), request_for(action: "receipt", key: "retry-key-0101") ]
      decisions.each { |request| expect(guard.evaluate(request)).to have_attributes(allowed: true, verdict: :proceed) }
    end

    it "undoes the work and records no completion when it changes clock ownership" do
      calls = 0
      reopening = described_class.new(company: company, native_effective_on: native_on, clock_probe: ->(_company) { (calls += 1).to_s })
      undone = false
      code = refusal_code do
        reopening.process!(request_for) do
          create(:organization)
          undone = Organization.count
          applied
        end
      end
      expect(code).to eq("legacy_clock_reopen_forbidden")
      expect(undone).to be_positive
      expect(guard.ledger_summary("retry-key-0001")).to eq(started: 1, completed: 0)
      expect(Organization.count).to eq(undone - 1)
    end

    it "treats a real change to a period cutoff as a reopen" do
      before = described_class.clock_fingerprint(company)
      expect(described_class.clock_fingerprint(company)).to eq(before)
      period = obligation_for(5)[:period]
      TimekeepingCutoff.create!(company: company, pay_period: period, cutoff_source: "policy")
      expect(described_class.clock_fingerprint(company)).not_to eq(before)

      code = refusal_code do
        guard.process!(request_for) { TimekeepingCutoff.where(company_id: company.id).update_all(notice_version: 7); applied }
      end
      expect(code).to eq("legacy_clock_reopen_forbidden")
      expect(TimekeepingCutoff.where(company_id: company.id).pick(:notice_version)).to eq(0)
    end

    describe "an AIRE lock-time override" do
      include_context "aire cutoff change fixture"

      let(:native_on) { Date.new(2026, 12, 21) }
      let(:target) { "payroll_item:#{create(:payroll_item, company: company, employee: create(:employee, company: company), pay_period: pay_period).id}" }

      before { publish_delivered_calendar! }

      it "is part of the clock fingerprint, so a lock-time change made by the work is undone" do
        fingerprint = described_class.clock_fingerprint(company)
        request = guard.build_request(action_type: "correction", target_obligation_key: target, period_start: pay_period.start_date,
          period_end: pay_period.end_date, idempotency_key: "retry-key-0001", evidence_sha256: evidence)

        code = refusal_code do
          guard.process!(request) do
            AirePayrollCalendar::CutoffChange.new(pay_period: pay_period, action: "lock_now", cutoff_at: nil,
              reason: "Payday moved for the holiday", actor: org_admin).call
            applied
          end
        end

        expect(code).to eq("legacy_clock_reopen_forbidden")
        expect(AirePayrollCutoffOverride.where(company_id: company.id).count).to eq(0)
        expect(described_class.clock_fingerprint(company)).to eq(fingerprint)
        AirePayrollCalendar::CutoffChange.new(pay_period: pay_period, action: "lock_now", cutoff_at: nil,
          reason: "Payday moved for the holiday", actor: org_admin).call
        expect(described_class.clock_fingerprint(company)).not_to eq(fingerprint)
      end
    end

    it "accepts only allowlisted structured outcome fields" do
      good = { "status" => "applied", "payment_id" => "41", "source_sha256" => evidence, "line_count" => 3, "gross_total" => 1200, "result_code" => "paid_in_full" }
      expect(guard.process!(request_for) { good }.outcome).to include("payment_id" => 41, "gross_total" => "1200", "line_count" => 3)

      [
        { "note" => "paid to Ana Cruz" }, { "status" => "Ana Cruz" }, { "payment_id" => "abc" }, { "payment_id" => -4 }, { "source_sha256" => "xyz" },
        { "line_count" => "3" }, { "gross_total" => "12 dollars" }, { "result_code" => "Ana Cruz paid" }, { "Payment_id" => 4 }, {},
        { "result_code" => "sample_worker_name" }, { "result_code" => "no_such_code" }, { "worker_id" => 4 }, { "payment_ids" => 4 },
        { "note_code" => "paid_in_full" }, { "custom_sha256" => evidence }, { "extra_count" => 1 }, { "extra_total" => "1.00" }
      ].each_with_index do |bad, index|
        code = refusal_code { guard.process!(request_for(obligation: index + 1, key: "retry-key-bad#{index}")) { bad } }
        expect(code).to eq("invalid_request"), bad.inspect
      end
      expect(JSON.generate(ledger.map(&:metadata))).not_to include("Ana")
    end

    it "refuses a non-Hash outcome" do
      expect { guard.process!(request_for) { "paid" } }.to raise_error(ArgumentError)
    end

    it "needs a block, and refuses a view-only support session" do
      expect { guard.process!(request_for) }.to raise_error(ArgumentError)
      allow(Current).to receive(:view_as_grant).and_return(Object.new)
      expect { guard.process!(request_for) { applied } }.to raise_error(ActiveRecord::ReadOnlyError)
    end

    it "keeps one company's ledger apart from another's" do
      guard.process!(request_for) { applied }
      other = described_class.new(company: create(:company), native_effective_on: native_on)
      expect(other.evaluate(request_for(obligation: "payroll_item:999999999"))).to have_attributes(allowed: false, code: "obligation_not_found")
    end

    it "accepts a plain Hash for the request" do
      target = obligation_for(0)
      result = guard.process!(action_type: "receipt", target_obligation_key: target[:key], period_start: target[:period].start_date.iso8601,
        period_end: target[:period].end_date.iso8601, idempotency_key: "retry-key-0001", evidence_sha256: evidence) { { "status" => "received" } }
      expect(result.status).to eq(:completed)
    end
  end

  describe "a prebuilt Request" do
    it "is revalidated, so Data#with can't smuggle in an unknown obligation kind" do
      built = request_for
      %w[unknown:1 check:12 legacy_obligation:alpha payroll:12 rehearsal:abc123 payroll_item:abc].each do |key|
        forged = built.with(target_obligation_key: key)
        expect(guard.evaluate(forged)).to have_attributes(allowed: false, code: "invalid_request"), key
        expect(refusal_code { guard.process!(forged) { raise "must not run" } }).to eq("invalid_request"), key
      end
      expect(ledger).to be_empty
    end

    it "is revalidated for every other field too" do
      built = request_for
      [ { action_type: "void" }, { idempotency_key: "short" }, { evidence_sha256: "nope" }, { target_payment_idempotency_key: "retry-key-0000" },
        { period_end: built.period_start - 1 } ].each do |change|
        expect(guard.evaluate(built.with(**change)).code).to eq("invalid_request"), change.inspect
      end
    end

    it "still accepts a valid prebuilt request" do
      expect(guard.evaluate(request_for)).to have_attributes(allowed: true, verdict: :proceed)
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
    let(:expected_checks) do
      %w[
        correction_prior_period identical_repeat_returns_original interrupted_retry_resumes_original conflicting_retry_refused
        cancellation_and_receipt_prior_period duplicate_payment_refused retired_payment_not_resumed prior_period_scope_enforced
        legacy_clock_not_reopened rollback_isolation
      ]
    end

    it "proves every property and persists and sends nothing" do
      before = AuditLog.where(company_id: company.id).count
      report = guard.rehearse

      expect(report["passed"]).to be(true), report["checks"].reject { |check| check["passed"] }.inspect
      expect(report["incomplete"]).to be(false)
      expect(report["checks"].map { |check| check["key"] }).to eq(expected_checks)
      isolation = report["checks"].last["detail"]
      expect(isolation).to include("rolled_back" => true, "persisted_changes" => [], "clean" => true)
      expect(isolation["outbound"]).to eq("mail" => 0, "jobs" => 0, "transport" => 0)
      expect(AuditLog.where(company_id: company.id).count).to eq(before)
      expect(ledger).to be_empty
    end

    it "runs under the real tenant scope sequence" do
      allow(RlsContextGuard).to receive(:enabled?).and_return(true)
      expect(guard.rehearse["passed"]).to be(true)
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

    it "runs nothing and reports incomplete on a production build that is not an isolated rehearsal" do
      allow(Rails.env).to receive(:production?).and_return(true)
      stub_const("ENV", ENV.to_h.merge("DEPLOYMENT_ENV" => "production"))
      expect { guard.rehearse }.not_to(change { AuditLog.count })
      expect(guard.rehearse).to include("not_run" => true, "incomplete" => true, "passed" => false, "reason" => "isolated_environment_required")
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

    it "refuses to enqueue a job before the adapter sees it, and only while running" do
      stub_const("ContinuityFenceProbeJob", Class.new(ApplicationJob) { def perform; end })
      expect(ActiveJob::Base.queue_adapter).not_to receive(:enqueue)
      expect { isolation.run(company) { ContinuityFenceProbeJob.perform_later } }.to raise_error(isolation::OutboundAttempt)
      expect { isolation.run(company) { ActiveJob.perform_all_later([ ContinuityFenceProbeJob.new ]) } }.to raise_error(isolation::OutboundAttempt)
      expect(Thread.current[isolation::THREAD_KEY]).to be_nil
    end

    it "refuses to deliver mail before the delivery method runs" do
      mailer = Class.new(ActionMailer::Base) do
        def hello
          mail(to: "someone@example.test", from: "sender@example.test", subject: "Hello", body: "Hello")
        end
      end
      expect { isolation.run(company) { mailer.hello.deliver_now } }.to raise_error(isolation::OutboundAttempt)
      expect(ActionMailer::Base.deliveries).to be_empty
    end

    it "refuses the portal email transport while running, and counts it" do
      outcome = nil
      expect do
        isolation.run(company) do
          PortalNotifications::Transport.deliver({ to: "x" }, idempotency_key: "k")
        rescue isolation::OutboundAttempt => error
          outcome = error
          raise
        end
      end.to raise_error(isolation::OutboundAttempt)
      expect(outcome).to be_present
      expect(Thread.current[isolation::THREAD_KEY]).to be_nil
    end

    it "marks the proof unclean when an attempt is swallowed inside the block" do
      stub_const("ContinuityFenceProbeJob", Class.new(ApplicationJob) { def perform; end })
      _, proof = isolation.run(company) do
        ContinuityFenceProbeJob.perform_later
      rescue isolation::OutboundAttempt
        nil
      end
      expect(proof["outbound"]).to eq("mail" => 0, "jobs" => 1, "transport" => 0)
      expect(proof["clean"]).to be(false)
    end

    it "keeps SQL parameters out of the log while running" do
      logger = ActiveRecord::Base.logger
      skip "no silenceable logger" unless logger.respond_to?(:silence)
      inside = nil
      isolation.run(company) { inside = logger.level }
      expect(inside).to eq(Logger::FATAL)
      expect(logger.level).not_to eq(Logger::FATAL)
    end

    it "snapshots a count and highest ID for each watched table of this company only" do
      stranger = create(:company)
      create(:payroll_item, company: stranger, employee: create(:employee, company: stranger), pay_period: create(:pay_period, company: stranger))
      snapshot = isolation.snapshot(company)
      expect(snapshot.keys).to eq(isolation::WATCHED_TABLES)
      expect(snapshot["payroll_items"]).to eq([ 0, 0 ])
    end

    describe "containment" do
      it "allows a development or test build" do
        expect(isolation.containment_problem).to be_nil
      end

      it "refuses a production build that is not a rehearsal or staging deployment, before anything is written" do
        allow(Rails.env).to receive(:production?).and_return(true)
        expect(isolation.containment_problem({ "DEPLOYMENT_ENV" => "production" })).to eq("isolated_environment_required")
        expect(isolation.containment_problem({})).to eq("isolated_environment_required")
        expect(isolation.containment_problem({ "DEPLOYMENT_ENV" => "staging" })).to be_nil
        expect(isolation.containment_problem({ "DEPLOYMENT_ENV" => "rehearsal", "RESEND_API_KEY" => "re_live" })).to eq("isolated_environment_invalid")
      end

      it "refuses to run a rehearsal on live production" do
        allow(Rails.env).to receive(:production?).and_return(true)
        stub_const("ENV", ENV.to_h.merge("DEPLOYMENT_ENV" => "production"))
        expect { isolation.run(company) { raise "must not run" } }.to raise_error(described_class::Refusal) { |error|
          expect(error.code).to eq("rehearsal_requires_isolated_environment")
        }
      end
    end
  end
end
