# frozen_string_literal: true

require "rails_helper"
require "timeout"

# A saved transmittal prints the check numbers it saved. Generating it takes
# the check write lock, so a check whose number is being cleared or changed
# at the same moment is waited for and then seen as it is: the packet is
# refused, never printed with a number the check no longer has.
RSpec.describe GeneralTransmittalArtifactService, :postgres_concurrency do
  self.use_transactional_tests = false

  let!(:organization) { create(:organization, name: "Transmittal Concurrency #{SecureRandom.hex(4)}") }
  let!(:company) { create(:company, organization: organization, check_stock_type: "bottom_check") }
  let!(:admin) { create(:user, company: company, organization: organization, role: "admin", name: "Transmittal Admin") }
  let!(:check) do
    create(:non_employee_check, :standalone, company: company, payable_to: "Guam DRT", check_number: "7000")
  end
  let!(:transmittal) do
    create(:general_transmittal, company: company).tap do |record|
      record.items << GeneralTransmittalItem.from_non_employee_check(check, position: 0)
    end
  end
  let(:storage) do
    Class.new do
      attr_reader :uploads

      def initialize = @uploads = []
      def upload(key, *) = @uploads << key
      def delete(*) = nil
    end.new
  end

  after { cleanup! }

  # The holder clears (or changes) the number under the check write lock and
  # holds it; generation starts, must wait on that lock, then sees the change.
  def overlap(change)
    locked = Queue.new
    resume = Queue.new
    waiter_pid = Queue.new
    results = Queue.new
    holder = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        TenantScope.with_company(company.id) do
          ApplicationRecord.transaction do
            CheckWriteLock.lock!(company_id: company.id)
            NonEmployeeCheck.where(id: check.id).update_all(change)
            locked << true
            resume.pop
          end
        end
      end
    rescue StandardError => e
      locked << e
    end
    held = Timeout.timeout(10) { locked.pop }
    raise held if held.is_a?(Exception)

    waiter = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        waiter_pid << ActiveRecord::Base.connection.select_value("SELECT pg_backend_pid()")
        results << TenantScope.with_company(company.id) do
          described_class.new(transmittal: GeneralTransmittal.find(transmittal.id), actor: User.find(admin.id), storage: storage).generate!
        end
      rescue StandardError => e
        results << e
      end
    end
    begin
      wait_for_database_lock!(Timeout.timeout(5) { waiter_pid.pop })
    ensure
      resume << true
      [ holder, waiter ].each { |thread| Timeout.timeout(15) { thread.join } }
    end
    results.pop
  end

  it "waits for a number being cleared and then refuses the packet, naming the item" do
    outcome = overlap(check_number: nil)

    expect(outcome).to be_a(GeneralTransmittalArtifactService::StaleSource)
    expect(outcome.message).to include("Check for Guam DRT").and include("no number yet")
    expect(storage.uploads).to be_empty
    expect(GeneralTransmittalArtifact.where(general_transmittal_id: transmittal.id)).to be_empty
  end

  it "waits for a renumber and then refuses to print the saved number" do
    outcome = overlap(check_number: "7001")

    expect(outcome).to be_a(GeneralTransmittalArtifactService::StaleSource)
    expect(outcome.message).to include("#7000").and include("#7001")
    expect(storage.uploads).to be_empty
  end

  # Refresh (UnifiedTransmittalBootstrapService) and generation lock the same
  # packet. Refresh is paused just before it locks the packet, holding what
  # it took first; generation then starts. With one lock order (company,
  # pay period, packet, checks) generation waits on the company and both
  # finish; with Refresh taking the period first and generation the packet
  # first, they deadlock (PG::TRDeadlockDetected).
  it "lets a Refresh and a generation of the same pay-run packet wait for each other instead of deadlocking" do
    period = create(:pay_period, company: company, start_date: Date.new(2026, 11, 16), end_date: Date.new(2026, 11, 30),
      pay_date: Date.new(2026, 12, 5))
    period_check = create(:non_employee_check, company: company, pay_period: period, payable_to: "Guam DRT FIT", check_number: "7100")
    # The pay run's packet as Refresh first builds it, listing its check.
    packet = TenantScope.with_company(company.id) do
      UnifiedTransmittalBootstrapService.new(pay_period: period, actor: admin).call
    end
    expect(packet.items.map(&:source_id)).to include(period_check.id)

    paused = Queue.new
    resume = Queue.new
    allow(GeneralTransmittal).to receive(:lock).and_wrap_original do |original, *args|
      if Thread.current[:pause_before_packet]
        Thread.current[:pause_before_packet] = false
        paused << true
        resume.pop
      end
      original.call(*args)
    end

    results = Queue.new
    refresh = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        Thread.current[:pause_before_packet] = true
        results << [ :refresh, TenantScope.with_company(company.id) do
          UnifiedTransmittalBootstrapService.new(pay_period: PayPeriod.find(period.id), actor: User.find(admin.id)).call
        end ]
      rescue StandardError => e
        paused << e
        results << [ :refresh, e ]
      end
    end
    reached = Timeout.timeout(10) { paused.pop }
    raise reached if reached.is_a?(Exception)

    generator_pid = Queue.new
    generation = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        generator_pid << ActiveRecord::Base.connection.select_value("SELECT pg_backend_pid()")
        results << [ :generate, TenantScope.with_company(company.id) do
          described_class.new(transmittal: GeneralTransmittal.find(packet.id), actor: User.find(admin.id), storage: storage).generate!
        end ]
      rescue StandardError => e
        results << [ :generate, e ]
      end
    end
    begin
      wait_for_database_lock!(Timeout.timeout(5) { generator_pid.pop })
    ensure
      resume << true
      [ refresh, generation ].each { |thread| Timeout.timeout(20) { thread.join } }
    end

    outcomes = 2.times.map { results.pop }.to_h
    errors = outcomes.values.grep(Exception)
    expect(errors).to be_empty, -> { errors.map { |error| "#{error.class}: #{error.message.lines.first}" }.join("; ") }
    expect(outcomes.fetch(:generate)).to be_present
    expect(storage.uploads.size).to eq(1)
  end

  def wait_for_database_lock!(backend_pid)
    pid = Integer(backend_pid)
    Timeout.timeout(5) do
      loop do
        state = ActiveRecord::Base.connection.select_value("SELECT wait_event_type FROM pg_stat_activity WHERE pid = #{pid}")
        break if state == "Lock"

        sleep 0.01
      end
    end
  end

  # Removes only this example's rows, children first (a delete a child row
  # still blocks is retried on the next pass), with the append-only user
  # triggers off on just these tables for the cleanup's own transaction.
  def cleanup!
    connection = ActiveRecord::Base.connection
    columns = connection.select_rows(<<~SQL).group_by(&:last).transform_values { |rows| rows.map(&:first) }
      SELECT table_name, column_name FROM information_schema.columns
      WHERE table_schema = current_schema() AND table_name NOT LIKE 'pg_%'
        AND column_name IN ('company_id', 'organization_id', 'user_id')
        AND table_name IN (SELECT table_name FROM information_schema.tables WHERE table_schema = current_schema() AND table_type = 'BASE TABLE')
    SQL
    user_ids = User.unscoped.where(organization_id: organization.id).or(User.unscoped.where(company_id: company.id)).pluck(:id)
    ids = { "company_id" => [ company.id ], "user_id" => user_ids, "organization_id" => [ organization.id ] }
    deletes = ids.flat_map do |column, values|
      next [] if values.empty?

      Array(columns[column]).map { |table| [ table, "#{column} IN (#{values.join(',')})" ] }
    end
    deletes += [ [ "users", "id IN (#{user_ids.presence&.join(',') || 'NULL'})" ],
                 [ "companies", "id IN (#{company.id})" ], [ "organizations", "id IN (#{organization.id})" ] ]
    tables = deletes.map(&:first).uniq
    TenantScope.as_system(reason: "Clean transmittal concurrency fixtures") do
      connection.transaction do
        tables.each { |table| connection.execute("ALTER TABLE #{connection.quote_table_name(table)} DISABLE TRIGGER USER") }
        pending = deletes
        (deletes.size + 1).times do
          break if pending.empty?

          pending = pending.reject do |table, condition|
            connection.transaction(requires_new: true) { connection.execute("DELETE FROM #{connection.quote_table_name(table)} WHERE #{condition}") }
            true
          rescue ActiveRecord::InvalidForeignKey
            false
          end
        end
        raise "Fixture rows still referenced: #{pending.map(&:first).uniq.join(', ')}" if pending.any?

        connection.execute("SET CONSTRAINTS ALL IMMEDIATE")
        tables.each { |table| connection.execute("ALTER TABLE #{connection.quote_table_name(table)} ENABLE TRIGGER USER") }
      end
    end
  end
end
