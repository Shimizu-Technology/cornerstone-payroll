# frozen_string_literal: true

require "rails_helper"
require "timeout"

# p1.08 B5: two writers on a company with no policy row yet. Both read "no
# row" under the company lock, then both insert; the unique company index
# makes the second wait for the first and fail, and that failure is the same
# clean 409 as a stale version, with nothing written for the loser.
RSpec.describe "Timekeeping::PolicySettings concurrency", type: :model do
  self.use_transactional_tests = false

  def thread_wait_seconds = 10

  let!(:organization) { create(:organization, slug: "policy-conc-org-#{SecureRandom.hex(4)}") }
  let!(:company) { create(:company, organization: organization, name: "Policy Concurrency Co #{SecureRandom.hex(3)}") }
  let!(:actor) do
    create(:user, role: :super_admin, organization: organization, company: company, email: "policy-conc-#{SecureRandom.hex(4)}@example.com")
  end

  after do
    ActiveRecord::Base.connection_pool.with_connection do |conn|
      conn.execute(<<~SQL)
        SET LOCAL lock_timeout = '5s';
        SET LOCAL row_security = off;
        ALTER TABLE timekeeping_policy_settings DISABLE TRIGGER ALL;
        ALTER TABLE audit_logs DISABLE TRIGGER ALL;
        DELETE FROM timekeeping_policy_settings WHERE company_id = #{company.id};
        DELETE FROM audit_logs WHERE company_id = #{company.id};
        DELETE FROM users WHERE id = #{actor.id};
        DELETE FROM companies WHERE id = #{company.id};
        DELETE FROM organizations WHERE id = #{organization.id};
        ALTER TABLE timekeeping_policy_settings ENABLE TRIGGER ALL;
        ALTER TABLE audit_logs ENABLE TRIGGER ALL;
      SQL
    end
  end

  # Holds each new row's insert until both writers have read "no row", so the
  # two really do race to the unique index. Returns what the test needs to
  # release them.
  def hold_inserts_until_both_arrive
    arrived = Queue.new
    release = Queue.new
    allow_any_instance_of(TimekeepingPolicySetting).to receive(:save!).and_wrap_original do |original, *args|
      unless original.receiver.persisted?
        arrived << true
        Timeout.timeout(thread_wait_seconds) { release.pop }
      end
      original.call(*args)
    end
    [ arrived, release ]
  end

  def writer(results, &block)
    Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        block.call
        results << :saved
      rescue StandardError => e
        results << e
      end
    end
  end

  def race(first, second)
    arrived, release = hold_inserts_until_both_arrive
    results = Queue.new
    threads = [ writer(results, &first), writer(results, &second) ]
    2.times { Timeout.timeout(thread_wait_seconds) { arrived.pop } }
    2.times { release << true }
    threads.each { |thread| raise "writer did not finish within #{thread_wait_seconds}s" unless thread.join(thread_wait_seconds) }
    2.times.map { results.pop }
  ensure
    2.times { release << true } if release
    threads&.each { |thread| thread.kill if thread.alive? }
  end

  def expect_one_winner_and_a_clean_conflict(outcomes)
    expect(outcomes.count(:saved)).to eq(1), outcomes.inspect
    loser = outcomes.find { |outcome| outcome != :saved }
    expect(loser).to be_a(Timekeeping::PolicySettings::Error), loser.inspect
    expect([ loser.code, loser.status ]).to eq([ "policy_settings_conflict", :conflict ])
  end

  def policy_audit_actions
    AuditLog.where(company_id: company.id).where("action LIKE 'timekeeping_policy#%'").pluck(:action)
  end

  it "answers a clean 409 to the loser when two first saves race, and writes one row and one audit entry" do
    save = ->(hours) { -> { Timekeeping::PolicySettings.update!(company: company, actor: actor, attributes: { "stale_shift_hours" => hours }, expected_version: 1) } }

    outcomes = race(save.call(16), save.call(18))

    expect_one_winner_and_a_clean_conflict(outcomes)
    expect(TimekeepingPolicySetting.where(company_id: company.id).count).to eq(1)
    expect(TimekeepingPolicySetting.find_by!(company_id: company.id).version).to eq(2)
    expect(policy_audit_actions).to eq([ "timekeeping_policy#settings_updated" ])
  end

  it "answers a clean 409 when a first save races a first wording approval, and writes one row and one audit entry" do
    update = -> { Timekeeping::PolicySettings.update!(company: company, actor: actor, attributes: { "stale_shift_hours" => 16 }, expected_version: 1) }
    approve = -> { Timekeeping::PolicySettings.record_wording_approval!(company: company, actor: actor, note: "Confirmed", expected_version: 1, expected_wording_revision: Timekeeping::PolicySettings::KIOSK_WORDING_REVISION) }

    outcomes = race(update, approve)

    expect_one_winner_and_a_clean_conflict(outcomes)
    row = TimekeepingPolicySetting.find_by!(company_id: company.id)
    expect(TimekeepingPolicySetting.where(company_id: company.id).count).to eq(1)
    expect(row.version).to eq(2)
    expect(policy_audit_actions.size).to eq(1)
    # Whichever won left a consistent row: the approval and its revision
    # come together or not at all.
    expect([ row.kiosk_wording_approved_at.nil?, row.kiosk_wording_approved_revision.nil? ].uniq.size).to eq(1)
  end
end
