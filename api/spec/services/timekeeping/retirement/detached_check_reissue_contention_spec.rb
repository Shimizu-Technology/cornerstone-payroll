# frozen_string_literal: true

require "rails_helper"
require "timeout"

# p5.04 (#901): two operators retiring the same legacy check at once, on real
# commits. The second waits on the first's check write lock, then sees its
# result: the same request replays, a different one finds the check retired.
# Never two replacements, two reserved numbers or two proofs.
RSpec.describe Timekeeping::Retirement::DetachedCheckReissueService, :postgres_concurrency, :detached_check_corrections do
  self.use_transactional_tests = false

  prepend_before { @floor = committed_floor }
  after { purge_committed_rows!(@floor) }

  let!(:check) { build_legacy_check! }

  before { enable_detached_gate! }

  # The first caller holds every lock until released; the second starts once
  # the first is inside, and must wait for it.
  def race(first_params, second_params)
    inside = Queue.new
    release = Queue.new
    calls = 0
    allow(Timekeeping::Retirement::DetachedCheckCorrectionGate).to receive(:authorize!).and_wrap_original do |original, *args|
      user = original.call(*args)
      if (calls += 1) == 1
        inside << true
        release.pop
      end
      user
    end
    results = Queue.new
    backends = Queue.new
    run = lambda do |params|
      Thread.new do
        started = false
        ActiveRecord::Base.connection_pool.with_connection do
          backends << ActiveRecord::Base.connection.select_value("SELECT pg_backend_pid()")
          started = true
          results << described_class.new(payroll_item: PayrollItem.find(check.item.id), actor: User.find(check.admin.id), params: params).call
        end
      rescue StandardError => e
        # A worker that never started reports to the thread waiting for it.
        backends << e unless started
        results << e
      end
    end
    threads = []
    begin
      threads << run.call(first_params)
      backend_pid!(backends)
      raise "Timed out waiting for the first caller to take its locks" unless inside.pop(timeout: 10)

      threads << run.call(second_params)
      wait_for_lock!(backend_pid!(backends))
    ensure
      # Always released and joined before the fixtures are purged, even
      # after a timeout, so no open transaction holds a lock into cleanup.
      release << true
      threads.each { |thread| thread.join(15) || thread.kill.join(5) }
    end
    2.times.map { results.pop(timeout: 5) || raise("Timed out waiting for a caller's result") }
  end

  # A worker's backend PID, within a deadline; a worker that failed to
  # start raises its error here.
  def backend_pid!(backends)
    pid = backends.pop(timeout: 10)
    raise "Timed out waiting for a caller to start" if pid.nil?
    raise pid if pid.is_a?(Exception)

    pid
  end

  def wait_for_lock!(backend_pid)
    Timeout.timeout(10) do
      loop do
        state = ActiveRecord::Base.connection.select_value(
          "SELECT wait_event_type FROM pg_stat_activity WHERE pid = #{Integer(backend_pid)}"
        )
        break if state == "Lock"

        sleep 0.01
      end
    end
  end

  it "replays the same request for the second caller, with one replacement and one reserved number" do
    params = stop_payment_params(check)
    number = check.company.reload.next_check_number
    outcomes = race(params, params)

    expect(outcomes).to all(be_a(Timekeeping::Retirement::DetachedProofWrite::Outcome))
    expect(outcomes.map(&:replayed)).to contain_exactly(false, true)
    expect(outcomes.map(&:payload).uniq.size).to eq(1)
    expect(CheckNonClearingProof.where(company_id: check.company.id).count).to eq(1)
    expect(check.company.reload.next_check_number).to eq(number + 1)
    expect(CheckEvent.where(payroll_item_id: check.item.id, event_type: "reprinted").count).to eq(1)
  end

  it "refuses a different request for the retired check once the first commits" do
    outcomes = race(stop_payment_params(check), stop_payment_params(check))

    expect(outcomes.count { |outcome| outcome.is_a?(Timekeeping::Retirement::DetachedProofWrite::Outcome) }).to eq(1)
    refusal = outcomes.find { |outcome| outcome.is_a?(Exception) }
    expect(refusal).to be_a(Timekeeping::Retirement::DetachedInstrumentRetirementPolicy::Refusal)
    expect(refusal.message).to match(/number changed/)
    expect(CheckNonClearingProof.where(company_id: check.company.id).count).to eq(1)
    expect(CheckEvent.where(payroll_item_id: check.item.id, event_type: "reprinted").count).to eq(1)
  end
end
