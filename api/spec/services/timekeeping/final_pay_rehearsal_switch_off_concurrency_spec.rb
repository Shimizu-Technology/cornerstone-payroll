# frozen_string_literal: true

require "rails_helper"
require "timeout"

# AP-8: a final pay rehearsal write takes Organization -> Company -> both open
# switches (FOR SHARE) before it writes, and ModuleSwitch.turn_off! takes
# Organization -> Company -> the switch, then its open children. So one always waits for the other
# without a deadlock, and no write lands after a committed switch-off.
RSpec.describe "Final pay rehearsal switch-off against a write in flight", :postgres_concurrency do
  include FinalPayRealCompanyHelpers

  self.use_transactional_tests = false

  let!(:token) { SecureRandom.hex(4) }
  let!(:organization) { create(:organization, slug: "ap8-lock-org-#{token}", client_limit: 5) }
  let!(:company) { real_final_pay_company!(organization: organization, name: "AP8 Lock Co #{token}") }
  let!(:admin) do
    create(:user, role: :org_admin, company: company, organization: organization, email: "ap8-lock-admin-#{token}@example.test",
      clerk_id: "ap8_lock_admin_#{token}")
  end
  let(:key) { ModuleSwitch::FINAL_PAY_REHEARSAL_KEY }
  let(:rehearsal) do
    attributes = raw_final_pay_rehearsal_attributes(company, admin, separated_on: 6.days.ago.to_date)
    TenantScope.with_company(company.id) do
      TimekeepingFinalPayRehearsal.insert_all!([ attributes ])
      TimekeepingFinalPayRehearsal.find_by!(company_id: company.id)
    end
  end

  before do
    turn_real_phone_clock_on!(company, admin)
    turn_final_pay_on!(company, admin)
    rehearsal
  end

  after do
    ActiveRecord::Base.connection_pool.with_connection do |conn|
      conn.transaction do
        conn.execute("SET LOCAL lock_timeout = '5s'")
        conn.execute("SET LOCAL row_security = off")
        tables = conn.select_values(<<~SQL)
          SELECT c.table_name FROM information_schema.columns c
          JOIN information_schema.tables t ON t.table_name = c.table_name AND t.table_schema = c.table_schema
          WHERE c.table_schema = current_schema() AND c.column_name = 'company_id' AND t.table_type = 'BASE TABLE'
        SQL
        all = (tables + %w[users companies organizations]).uniq
        all.each { |table| conn.execute("ALTER TABLE #{conn.quote_table_name(table)} DISABLE TRIGGER ALL") }
        tables.each { |table| conn.execute("DELETE FROM #{conn.quote_table_name(table)} WHERE company_id = #{company.id}") }
        conn.execute("DELETE FROM audit_logs WHERE organization_id = #{organization.id}")
        conn.execute("DELETE FROM users WHERE id = #{admin.id}")
        conn.execute("DELETE FROM companies WHERE id = #{company.id}")
        conn.execute("DELETE FROM organizations WHERE id = #{organization.id}")
        all.each { |table| conn.execute("ALTER TABLE #{conn.quote_table_name(table)} ENABLE TRIGGER ALL") }
      end
    end
  end

  def in_thread(pid_queue = nil)
    Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        pid_queue << conn.select_value("SELECT pg_backend_pid()") if pid_queue
        TenantScope.with_company(company.id) { { value: yield } }
      end
    rescue StandardError => error
      { error: error }
    end
  end

  # Ends both threads before the after hook deletes the fixtures, so a failed
  # example never leaves a thread holding a lock on them.
  def finish_threads!(release, *threads)
    release&.push(true)
    threads.compact.each { |thread| thread.join(15) || thread.kill.join(5) }
  end

  def wait_for_lock_wait(pid)
    200.times do
      waiting = ActiveRecord::Base.uncached do
        ActiveRecord::Base.connection.select_value(
          ActiveRecord::Base.sanitize_sql_array([ "SELECT wait_event_type = 'Lock' FROM pg_stat_activity WHERE pid = ?", pid ])
        )
      end
      return if waiting

      sleep 0.02
    end
    raise "backend #{pid} never waited on a lock"
  end

  def turn_off!(closing_key)
    fresh = Company.find(company.id)
    ModuleSwitch.turn_off!(fresh, closing_key, actor: User.find(admin.id), expected_id: ModuleSwitch.open_activation_id(fresh, closing_key),
      reason: "Switch-off race")
  end

  def deliver!(revalidate: nil)
    Timekeeping::FinalPayRehearsal.new(company: Company.find(company.id), actor: User.find(admin.id), revalidate: revalidate)
      .record_delivery!(rehearsal_id: rehearsal.id, employee_id: rehearsal.employee_id, method: "paper_check",
        delivered_at: 1.minute.ago.iso8601, reference: "CHK-1042")
  end

  def stored
    TenantScope.with_company(company.id) do
      [ TimekeepingFinalPayRehearsal.find(rehearsal.id).status, TimekeepingFinalPayRehearsalEvent.where(company_id: company.id).pluck(:event_type) ]
    end
  end

  # Whether Final pay rehearsal and, when a parent was closed, every switch above it are off.
  def closed_switches
    keys = [ key ]
    keys << ModuleSwitch::PARENTS.fetch(keys.last) until keys.last == closing_key
    keys.map { |name| !ModuleSwitch.on?(Company.find(company.id), name) }.uniq
  end

  {
    "its own switch" => ModuleSwitch::FINAL_PAY_REHEARSAL_KEY,
    "Phone clock, which closes cutoff notices and Final pay rehearsal with it" => ModuleSwitch::PHONE_CLOCK_KEY
  }.each do |label, closed_key|
    context "turning off #{label}" do
      let(:closing_key) { closed_key }

      it "makes the switch-off wait for a write in flight, then refuses the next write and keeps the evidence" do
        held = Queue.new
        release = Queue.new
        # The gate calls revalidate with the Company and both switches locked.
        writer = in_thread { deliver!(revalidate: ->(_company) { held << true; Timeout.timeout(15) { release.pop } }) }
        Timeout.timeout(10) { held.pop }

        pid_queue = Queue.new
        turn_off = in_thread(pid_queue) { turn_off!(closing_key) }
        wait_for_lock_wait(Timeout.timeout(10) { pid_queue.pop })
        expect(turn_off).to be_alive

        release << true
        expect(Timeout.timeout(15) { writer.value }[:error]).to be_nil
        expect(Timeout.timeout(15) { turn_off.value }[:error]).to be_nil
        expect(closed_switches).to eq([ true ])
        expect(stored).to eq([ "delivered", [ "delivery_recorded" ] ])

        TenantScope.with_company(company.id) do
          expect { deliver! }.to raise_error(Timekeeping::FinalPayRehearsal::Error) { |error| expect(error.code).to eq("module_switched_off") }
        end
        expect(stored).to eq([ "delivered", [ "delivery_recorded" ] ])
      ensure
        finish_threads!(release, writer, turn_off)
      end

      it "makes a write wait for a switch-off in flight, then refuses it under the lock" do
        held = Queue.new
        release = Queue.new
        turn_off = in_thread do
          ActiveRecord::Base.transaction do
            turn_off!(closing_key)
            held << true
            Timeout.timeout(15) { release.pop }
          end
        end
        Timeout.timeout(10) { held.pop }

        # The write passes the first, unlocked check (the switch-off isn't committed yet) and waits.
        pid_queue = Queue.new
        writer = in_thread(pid_queue) { deliver! }
        wait_for_lock_wait(Timeout.timeout(10) { pid_queue.pop })
        expect(writer).to be_alive

        release << true
        expect(Timeout.timeout(15) { turn_off.value }[:error]).to be_nil
        error = Timeout.timeout(15) { writer.value }[:error]
        expect(error).to be_a(Timekeeping::FinalPayRehearsal::Error)
        expect([ error.code, error.status ]).to eq([ "module_switched_off", :not_found ])
        expect(closed_switches).to eq([ true ])
        expect(stored).to eq([ "calculated", [] ])
      ensure
        finish_threads!(release, writer, turn_off)
      end
    end
  end
end
