# frozen_string_literal: true

require "rails_helper"
require "timeout"

# p2.09 (#977): the Operations Board races, on two real connections.
# - A manual and a scheduled generation of the same period serialize on the
#   template and assignment locks; the second finds the first's cycle and
#   creates nothing.
# - Two template dependency edits that would close a loop serialize on the
#   template lock; the second is refused once the first commits.
# - Completing a dependent task and reopening its dependency serialize
#   (on the cycle's task locks in ID order, or on the trigger's FOR SHARE
#   lock for a bare SQL writer); the second is refused, never a deadlock.
RSpec.describe "Practice operations locking", :postgres_concurrency do
  self.use_transactional_tests = false

  let(:pool) { ActiveRecord::Base.connection_pool }

  before do
    @workers = []
    @organization = create(:organization)
    @seeded = TenantScope.with_tax_staff(@organization.id) do
      ApplicationRecord.transaction do
        client = TaxClient.create!(organization: @organization, client_type: "business", business_name: "Lock Sample LLC")
        template = PracticeOperationTemplate.create!(organization: @organization, name: "Monthly close", category: "bookkeeping")
        first = template.template_tasks.create!(organization: @organization, title: "Reconcile", position: 0)
        second = template.template_tasks.create!(organization: @organization, title: "Report", position: 10,
          dependency_template_task_ids: [ first.id ])
        assignment = PracticeClientOperationAssignment.create!(organization: @organization, tax_client: client, template: template)
        { client: client, template: template, template_tasks: [ first, second ], assignment: assignment }
      end
    end
  end

  after do
    @workers.each do |thread|
      Timeout.timeout(10) { thread.join }
    rescue StandardError
      raise if thread.alive?
    end

    ApplicationRecord.transaction do
      connection = ApplicationRecord.connection
      connection.execute("SET LOCAL session_replication_role = replica")
      RlsTables::RLS_TAX_PROTECTED_TABLES.each do |table|
        connection.execute("DELETE FROM #{connection.quote_table_name(table)} WHERE organization_id = #{@organization.id}")
      end
      FinanceBook.where(organization_id: @organization.id).delete_all
      Organization.where(id: @organization.id).delete_all
    end
  end

  # Runs the block in its own connection, transaction and scope (Tax staff
  # unless system: true); the thread's value is the block's value or the
  # error it raised.
  def worker(system: false)
    thread = Thread.new do
      pool.with_connection do |connection|
        connection.execute("SET lock_timeout = '10s'")
        run = -> { ApplicationRecord.transaction { yield connection } }
        if system
          TenantScope.as_tax_system(reason: "Spec scheduled generation", actor: "spec", organization_id: @organization.id, &run)
        else
          TenantScope.with_tax_staff(@organization.id, &run)
        end
      rescue ActiveRecord::ActiveRecordError => error
        error
      ensure
        connection.execute("RESET lock_timeout")
      end
    end
    @workers << thread
    thread
  end

  def pop(queue)
    Timeout.timeout(10) { queue.pop }
  end

  def wait_for_blocked(pid_queue)
    pid = pop(pid_queue)
    Timeout.timeout(10) do
      loop do
        waiting = pool.with_connection do |connection|
          connection.select_value("SELECT wait_event_type FROM pg_stat_activity WHERE pid = #{Integer(pid)}")
        end
        return if waiting == "Lock"

        sleep 0.02
      end
    end
  end

  def result(thread)
    Timeout.timeout(15) { thread.value }
  end

  def staff(&)
    TenantScope.with_tax_staff(@organization.id, &)
  end

  def generate_cycle!
    staff do
      ApplicationRecord.transaction do
        PracticeOperationCycleGenerator.generate!(assignment: PracticeClientOperationAssignment.find(@seeded[:assignment].id),
          date: Date.new(2026, 12, 8), mode: "manual").cycle
      end
    end
  end

  it "serializes a manual and a scheduled generation of one period into one cycle" do
    holding = Queue.new
    release = Queue.new
    scheduled_pid = Queue.new

    manual = worker do
      assignment = PracticeClientOperationAssignment.find(@seeded[:assignment].id)
      generated = PracticeOperationCycleGenerator.generate!(assignment: assignment, date: Date.new(2026, 12, 8), mode: "manual")
      holding << true
      pop(release)
      generated.created
    end
    pop(holding)
    scheduled = worker(system: true) do |connection|
      scheduled_pid << connection.select_value("SELECT pg_backend_pid()")
      PracticeOperationAutoGeneration.run!(organization_id: @organization.id, date: Date.new(2026, 12, 20))
    end
    wait_for_blocked(scheduled_pid)
    release << true

    expect(result(manual)).to be(true)
    summary = result(scheduled)
    expect(summary).to have_attributes(created_ids: [], existing_count: 1, failed_ids: [])
    cycles = staff { PracticeOperationCycle.for_organization(@organization).to_a }
    expect(cycles.map(&:period_key)).to eq([ "2026-12-01..2026-12-31" ])
    expect(cycles.first.generation_mode).to eq("manual")
    expect(staff { PracticeOperationTask.count }).to eq(2)
  end

  it "serializes two dependency edits that would close a loop, refusing the second" do
    first, second = @seeded[:template_tasks]
    third = staff { @seeded[:template].template_tasks.create!(organization: @organization, title: "File", position: 20) }
    holding = Queue.new
    release = Queue.new
    second_pid = Queue.new

    # Third now waits on Report, which waits on Reconcile.
    editing = worker do |connection|
      connection.execute("UPDATE practice_operation_template_tasks SET dependency_template_task_ids = ARRAY[#{second.id}]::bigint[] " \
        "WHERE id = #{third.id}")
      holding << true
      pop(release)
      :ok
    end
    pop(holding)
    # Reconcile waiting on File would close the loop.
    looping = worker do |connection|
      second_pid << connection.select_value("SELECT pg_backend_pid()")
      connection.execute("UPDATE practice_operation_template_tasks SET dependency_template_task_ids = ARRAY[#{third.id}]::bigint[] " \
        "WHERE id = #{first.id}")
      :ok
    end
    wait_for_blocked(second_pid)
    release << true

    expect(result(editing)).to eq(:ok)
    expect(result(looping)).to be_a(ActiveRecord::StatementInvalid)
      .and(have_attributes(message: /practice_operation_dependency_invalid: dependencies would form a cycle/))
    expect(staff { PracticeOperationTemplateTask.find(first.id).dependency_template_task_ids }).to eq([])
  end

  it "serializes completing a dependent task and reopening its dependency on the cycle's task locks" do
    cycle = generate_cycle!
    first, second = staff { cycle.tasks.ordered.to_a }
    staff { ApplicationRecord.transaction { PracticeOperationTask.find(first.id).update!(status: "done") } }
    holding = Queue.new
    release = Queue.new
    reopen_pid = Queue.new
    # The controller's order: every task of the cycle, locked by ID.
    lock_cycle = -> { PracticeOperationTask.where(practice_operation_cycle_id: cycle.id).order(:id).lock.to_a.index_by(&:id) }

    completing = worker do
      lock_cycle.call.fetch(second.id).update!(status: "done")
      holding << true
      pop(release)
      :ok
    end
    pop(holding)
    reopening = worker do |connection|
      reopen_pid << connection.select_value("SELECT pg_backend_pid()")
      lock_cycle.call.fetch(first.id).update!(status: "not_started")
      :ok
    end
    wait_for_blocked(reopen_pid)
    release << true

    expect(result(completing)).to eq(:ok)
    refusal = result(reopening)
    expect(refusal).to be_a(ActiveRecord::RecordInvalid)
    expect(refusal.record.errors).to be_of_kind(:status, :dependents_done)
    expect(staff { PracticeOperationTask.where(id: [ first.id, second.id ]).order(:id).pluck(:status) }).to eq(%w[done done])
  end

  it "makes bare SQL writers wait on the dependency's FOR SHARE lock and refuses the loser, in either order, without deadlock" do
    cycle = generate_cycle!
    first, second = staff { cycle.tasks.ordered.to_a }
    complete_second = "UPDATE practice_operation_tasks SET status = 'done', completed_at = now() WHERE id = #{second.id}"
    reopen_first = "UPDATE practice_operation_tasks SET status = 'not_started', completed_at = NULL WHERE id = #{first.id}"
    run_race = lambda do |winner_sql, loser_sql|
      holding = Queue.new
      release = Queue.new
      loser_pid = Queue.new
      winner = worker do |connection|
        connection.execute(winner_sql)
        holding << true
        pop(release)
        :ok
      end
      pop(holding)
      loser = worker do |connection|
        loser_pid << connection.select_value("SELECT pg_backend_pid()")
        connection.execute(loser_sql)
        :ok
      end
      wait_for_blocked(loser_pid)
      release << true
      [ result(winner), result(loser) ]
    end

    set_status = ->(sql) { staff { ApplicationRecord.connection.execute(sql) } }
    set_status.call("UPDATE practice_operation_tasks SET status = 'done', completed_at = now() WHERE id = #{first.id}")
    winner, loser = run_race.call(complete_second, reopen_first)
    expect(winner).to eq(:ok)
    expect(loser).to have_attributes(message: /practice_operation_dependents_done/, cause: be_a(PG::CheckViolation))

    set_status.call("UPDATE practice_operation_tasks SET status = 'not_started', completed_at = NULL WHERE id = #{second.id}")
    winner, loser = run_race.call(reopen_first, complete_second)
    expect(winner).to eq(:ok)
    expect(loser).to have_attributes(message: /practice_operation_dependencies_incomplete/, cause: be_a(PG::CheckViolation))
    expect(staff { PracticeOperationTask.where(id: [ first.id, second.id ]).order(:id).pluck(:status) })
      .to eq(%w[not_started not_started])
  end
end
