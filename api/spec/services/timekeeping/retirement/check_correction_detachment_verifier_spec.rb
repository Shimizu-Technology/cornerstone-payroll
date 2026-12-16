# frozen_string_literal: true

require "rails_helper"

# p5.04 (#901): the rehearsal proves check corrections with AIRE detached,
# inside a savepoint that is always rolled back, with no HTTP and no
# TimeTracking::Client, and every affected table's rows byte-for-byte as they
# were. Dark: it does not rehearse with the gate off.
RSpec.describe Timekeeping::Retirement::CheckCorrectionDetachmentVerifier, :check_write_guard, :detached_check_corrections do
  include_context "detached AIRE correction fixtures"

  before do
    issue_original_check!
    verified_snapshot!(company, actor)
  end

  def verify
    described_class.new(company: company, actor: actor).verify
  end

  it "passes every mandatory check with positive evidence and leaves nothing behind" do
    enable_detached_gate!
    source_state = source.reload.attributes
    proofs = CheckNonClearingProof.count

    report = verify

    failures = report["checks"].reject { |check| check["status"] == "pass" }
    expect(failures).to be_empty, JSON.pretty_generate(failures)
    expect(report).to include("passed" => true, "incomplete" => false, "rehearsal_ran" => true)
    isolation = report["checks"].find { |check| check["key"] == "detached_legacy_isolation_and_rollback" }
    expect(isolation.dig("detail", "legacy_network_attempts")).to eq("network" => 0, "legacy_client" => 0, "legacy_source_host" => 0)
    expect(isolation.dig("detail", "rows_unchanged").values).to all(be(true))
    expect(isolation.dig("detail", "rows_unchanged").keys).to include("check_non_clearing_proofs", "audit_logs", "companies.next_check_number")
    expect(source.reload.attributes).to eq(source_state)
    expect(CheckNonClearingProof.count).to eq(proofs)
    expect(original_item.reload.check_number).to eq(original_item.check_number)
    expect(report["digest_sha256"]).to eq(described_class.digest(report.except("digest_sha256")))
    gate = report["checks"].find { |check| check["key"] == "non_clearing_proof_gate" }
    expect(gate.dig("detail", "refused").keys).to include("cleared_then_voided_check", "partial_allocations", "mixed_sources",
      "manual_allocations")
    expect(gate.dig("detail", "refused").values).to all(be(true))
    readers = report["checks"].find { |check| check["key"] == "detached_historical_readers" }
    expect(readers["detail"]).to include("hours_evidence_saved_only" => true, "payment_sync_read" => true)
    expect(readers.dig("detail", "receipts_read")).to be_positive
  end

  it "counts only the proof table's own guard as a database refusal" do
    enable_detached_gate!
    verifier = described_class.new(company: company, actor: actor)
    other = ActiveRecord::StatementInvalid.new("PG::CheckViolation: ERROR: some other constraint")
    expect { verifier.send(:refused?) { raise other } }.to raise_error(ActiveRecord::StatementInvalid)
    expect(verifier.send(:refused?) { raise Timekeeping::Retirement::DetachedInstrumentRetirementPolicy::Refusal, "no" }).to be(true)
    guard = begin
      ActiveRecord::Base.transaction(requires_new: true) do
        ApplicationRecord.connection.execute("TRUNCATE check_non_clearing_proofs")
      end
    rescue ActiveRecord::StatementInvalid => error
      error
    end
    expect(verifier.send(:refused?) { raise guard }).to be(true)
  end

  it "fails a probe whose setup was refused, never counting that refusal as the probe's" do
    enable_detached_gate!
    verifier = described_class.new(company: company, actor: actor)
    refusal = Timekeeping::Retirement::DetachedInstrumentRetirementPolicy::Refusal
    expect { verifier.send(:refused?) { verifier.send(:probe_setup!) { raise refusal, "setup" } } }
      .to raise_error(RuntimeError, /probe setup failed/)
    expect(verifier.send(:refused?) { verifier.send(:probe_setup!) { [] } && raise(refusal, "probed") }).to be(true)

    allow_any_instance_of(Timekeeping::Retirement::DetachedFinancialCorrectionService).to receive(:record_void_proof!)
      .and_raise(refusal, "setup refused")
    gate = verify["checks"].find { |check| check["key"] == "non_clearing_proof_gate" }
    expect(gate).to include("status" => "fail")
    expect(gate.dig("detail", "error_class")).to eq("RuntimeError")
  end

  it "carries no name, reference text or amount" do
    enable_detached_gate!
    text = JSON.generate(verify)
    expect(text).not_to include(employee.first_name, employee.last_name, "stop payment", original_item.net_pay.to_s)
  end

  it "does not rehearse with the gate off, and is not a pass" do
    report = verify
    expect(report).to include("passed" => false, "incomplete" => true, "rehearsal_ran" => false)
    expect(report["checks"].drop(1).map { |check| check.dig("detail", "reason") }.uniq).to eq([ "detached_gate_disabled" ])
  end
end
