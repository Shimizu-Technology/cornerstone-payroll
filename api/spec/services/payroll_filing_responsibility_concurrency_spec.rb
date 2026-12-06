# frozen_string_literal: true

require "rails_helper"
require "timeout"

RSpec.describe PayrollFilingResponsibilityRecorder, :postgres_concurrency, type: :model do
  self.use_transactional_tests = false

  let!(:organization) { Organization.create!(name: "History filing concurrency #{SecureRandom.hex(4)}") }
  let!(:company) { create(:company, organization: organization) }
  let!(:actor) { create(:user, company: company, organization: organization, role: "admin") }
  let!(:responsibility) { record_decision(company, actor, "cornerstone", "Before onboarding reversal").first }

  after do
    PayrollFilingResponsibility.where(company_id: company.id).delete_all
    with_audit_log_owner_escape_hatch { AuditLog.where(company_id: company.id).delete_all }
    actor.destroy!
    Company.where(id: company.id).delete_all
    Organization.where(id: organization.id).delete_all
  end

  it "keeps ownership rows unchanged and available to onboarding while a competing writer waits for the company lock" do
    writer_pid, result = Queue.new, Queue.new
    writer = nil
    Company.transaction do
      company.lock!
      writer = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do |connection|
          writer_pid << connection.raw_connection.backend_pid
          record_decision(Company.find(company.id), User.find(actor.id), "external_provider", "Reviewed after onboarding")
          result << :saved
        rescue StandardError => error
          result << error
        end
      end
      pid = Timeout.timeout(10) { writer_pid.pop }
      Timeout.timeout(10) do
        loop do
          ActiveRecord::Base.connection.execute("SELECT pg_stat_clear_snapshot()")
          waiting = ActiveRecord::Base.uncached do
            ActiveRecord::Base.connection.select_value("SELECT wait_event_type FROM pg_stat_activity WHERE pid = #{Integer(pid)}")
          end
          break if waiting == "Lock"
          sleep 0.01
        end
      end
      # A reversal must be able to inspect and restore these rows while it
      # owns Company. Without shared ordering, the writer locks this row and
      # then waits on Company's audit FK, creating a reversal deadlock/race.
      locked = PayrollFilingResponsibility.lock("FOR UPDATE NOWAIT").find(responsibility.id)
      expect(locked.responsible_party).to eq("cornerstone")
      expect(locked.notes).to eq("Before onboarding reversal")
      expect(result).to be_empty
    end
    Timeout.timeout(10) { writer.join }
    expect(result.pop).to eq(:saved)
    expect(responsibility.reload.responsible_party).to eq("external_provider")
    expect(AuditLog.where(company_id: company.id, action: "payroll_filing_responsibilities#recorded").count).to eq(2)
  ensure
    Timeout.timeout(10) { writer&.join }
  end

  [ :deactivated, :assignment_expired ].each do |revocation|
    it "refuses a filing write when #{revocation} while waiting for the company lock" do
      writer_pid, result = Queue.new, Queue.new
      writer = nil
      reviewer_home = create(:company, organization: organization) if revocation == :assignment_expired
      reviewer = revocation == :deactivated ? actor : create(:user, company: reviewer_home, organization: organization, role: "accountant")
      assignment = CompanyAssignment.create!(company: company, user: reviewer, granted_by: actor) if revocation == :assignment_expired
      audit_count = AuditLog.where(company_id: company.id).count
      Company.transaction do
        company.lock!
        writer = Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do |connection|
            writer_pid << connection.raw_connection.backend_pid
            record_decision(Company.find(company.id), User.find(reviewer.id), "external_provider", "Must not save")
            result << :saved
          rescue StandardError => error
            result << error
          end
        end
        pid = Timeout.timeout(30) { writer_pid.pop }
        Timeout.timeout(30) do
          loop do
            ActiveRecord::Base.connection.execute("SELECT pg_stat_clear_snapshot()")
            waiting = ActiveRecord::Base.uncached do
              ActiveRecord::Base.connection.select_value("SELECT wait_event_type FROM pg_stat_activity WHERE pid = #{Integer(pid)}")
            end
            break if waiting == "Lock"
            sleep 0.01
          end
        end
        if assignment
          assignment.update_columns(expires_at: 1.second.ago)
        else
          actor.update_columns(active: false)
        end
      end
      Timeout.timeout(30) { writer.join }
      expect(result.pop).to be_a(PayrollFilingResponsibilityPolicy::NotAuthorized)
      expect(responsibility.reload.responsible_party).to eq("cornerstone")
      expect(AuditLog.where(company_id: company.id).count).to eq(audit_count)
    ensure
      Timeout.timeout(30) { writer&.join }
      assignment&.destroy!
      reviewer&.destroy! if reviewer && reviewer != actor
      Company.where(id: reviewer_home&.id).delete_all
    end
  end

  it "leaves one complete W-2GU and 1099 pair when two paired saves race" do
    pairs = {
      cornerstone: { "w2_gu" => "cornerstone", "form_1099" => "cornerstone" },
      client: { "w2_gu" => "client", "form_1099" => "no_filing" }
    }
    pids, results, writers = Queue.new, Queue.new, []
    Company.transaction do
      company.lock!
      writers = pairs.map do |label, pair|
        Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do |connection|
            pids << connection.raw_connection.backend_pid
            described_class.new(company: Company.find(company.id), actor: User.find(actor.id), tax_year: 2026,
              imported_payroll_inclusion: "included", notes: "Paired save #{label}",
              decisions: pair.map { |type, party| { filing_types: [ type ], responsible_party: party } }).call
            results << :saved
          rescue StandardError => error
            results << error
          end
        end
      end
      waiting = Timeout.timeout(30) { Array.new(2) { pids.pop } }
      Timeout.timeout(30) do
        loop do
          ActiveRecord::Base.connection.execute("SELECT pg_stat_clear_snapshot()")
          blocked = ActiveRecord::Base.uncached do
            ActiveRecord::Base.connection.select_values(
              "SELECT pid FROM pg_stat_activity WHERE wait_event_type = 'Lock' AND pid IN (#{waiting.map { |pid| Integer(pid) }.join(',')})"
            )
          end
          break if blocked.length == 2
          sleep 0.01
        end
      end
    end
    Timeout.timeout(30) { writers.each(&:join) }
    expect(Array.new(2) { results.pop }).to eq([ :saved, :saved ])
    final = PayrollFilingResponsibility.where(company_id: company.id, tax_year: 2026, filing_type: %w[w2_gu form_1099])
      .pluck(:filing_type, :responsible_party).to_h
    expect(pairs.values).to include(final)
  ensure
    Timeout.timeout(30) { writers.each(&:join) }
  end

  def record_decision(client, user, party, note)
    described_class.new(company: client, actor: user, tax_year: 2026, quarter: 1,
      filing_types: [ "form_941" ], responsible_party: party,
      imported_payroll_inclusion: "included", notes: note).call
  end
end
