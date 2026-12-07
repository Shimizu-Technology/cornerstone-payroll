# frozen_string_literal: true

require "rails_helper"
require "timeout"

RSpec.describe "Fulfillment step prerequisite concurrency", :postgres_concurrency do
  self.use_transactional_tests = false

  let(:pool) { ActiveRecord::Base.connection_pool }

  before do
    @token = SecureRandom.hex(4)
    @organization = create(:organization, name: "Fulfillment concurrency #{@token}")
    @company = create(:company, organization: @organization, name: "Fulfillment Concurrency Co #{@token}")
    @actor = create(:user, organization: @organization, company: @company, role: :admin, email: "fs-conc-#{@token}@example.test")
    CompanyModuleSwitch.create!(company: @company, key: ModuleSwitch::FIRM_OPS_KEY, turned_on_at: Time.current, turned_on_by: @actor)
    @period = create(:pay_period, :committed, company: @company, pay_date: PayrollBusinessClock.today)
    FulfillmentSteps::Initializer.call(pay_period: @period, actor: @actor)
    @workers = []
  end

  after do
    @workers.each do |thread|
      Timeout.timeout(10) { thread.join }
    rescue StandardError
      raise if thread.alive?
    end

    pool.with_connection do |connection|
      connection.transaction do
        connection.execute("ALTER TABLE pay_period_fulfillment_step_events DISABLE TRIGGER pay_period_fulfillment_step_events_append_only")
        PayPeriodFulfillmentStepEvent.where(company_id: @company.id).delete_all
        connection.execute("ALTER TABLE pay_period_fulfillment_step_events ENABLE TRIGGER pay_period_fulfillment_step_events_append_only")
        PayPeriodFulfillmentStep.where(company_id: @company.id).delete_all
        PayPeriod.where(company_id: @company.id).delete_all
        with_audit_log_owner_escape_hatch { AuditLog.where(organization_id: @organization.id).delete_all }
        with_audit_log_owner_escape_hatch { AuditLog.where(company_id: @company.id).delete_all }
        connection.execute("ALTER TABLE company_module_switches DISABLE TRIGGER company_module_switches_close_once")
        CompanyModuleSwitch.where(company_id: @company.id).delete_all
        connection.execute("ALTER TABLE company_module_switches ENABLE TRIGGER company_module_switches_close_once")
        User.where(id: @actor.id).delete_all
        Organization.where(id: @organization.id).update_all(primary_company_id: nil)
        FinanceBook.where(organization_id: @organization.id).delete_all
        Company.where(id: @company.id).delete_all
        Organization.where(id: @organization.id).delete_all
      end
    end
  end

  def step(key)
    PayPeriodFulfillmentStep.find_by!(pay_period_id: @period.id, step_key: key)
  end

  def transition(key, status)
    target = step(key)
    FulfillmentSteps::TransitionService.update!(pay_period: PayPeriod.find(@period.id), step_id: target.id, actor: User.find(@actor.id),
      expected_lock_version: target.lock_version, changes: { "status" => status })
  rescue FulfillmentSteps::TransitionService::Invalid => error
    error
  end

  def worker(&block)
    thread = Thread.new { pool.with_connection(&block) }
    @workers << thread
    thread
  end

  # Holds the canonical lock chain, then makes a change once released.
  def holder(holding, release, &change)
    worker do
      ModuleSwitch.with_open_locks(Company.find(@company.id), [ ModuleSwitch::FIRM_OPS_KEY ], organization_lock: "FOR SHARE") do
        holding << true
        pop(release)
        change.call
      end
    end
  end

  # Starts a change from a second connection and reports its backend pid.
  def contender(started, &change)
    worker do
      started << ActiveRecord::Base.connection.select_value("SELECT pg_backend_pid()").to_i
      change.call
    end
  end

  def pop(queue)
    Timeout.timeout(10) { queue.pop }
  end

  def wait_for_lock_wait(pid)
    Timeout.timeout(10) do
      loop do
        waiting = pool.with_connection do |connection|
          connection.select_value("SELECT wait_event_type FROM pg_stat_activity WHERE pid = #{pid.to_i}")
        end
        return if waiting == "Lock"

        sleep 0.02
      end
    end
  end

  def outcome(thread)
    Timeout.timeout(10) { thread.value }
  end

  it "makes a dependent step wait for a prerequisite reopen and then refuses to start it" do
    step("prep_tax_checks").update_columns(status: "done", completed_at: Time.current)
    holding, release, started = Array.new(3) { Queue.new }

    reopener = holder(holding, release) { transition("prep_tax_checks", "in_progress") }
    pop(holding)
    starter = contender(started) { transition("drop_tax_checks", "in_progress") }
    wait_for_lock_wait(pop(started))
    release << true

    expect(outcome(reopener)).to have_attributes(step_key: "prep_tax_checks", status: "in_progress")
    expect(outcome(starter)).to be_a(FulfillmentSteps::TransitionService::Invalid)
    expect(outcome(starter).message).to start_with("Finish “Prepare FIT/GRT checks”")
    expect(step("drop_tax_checks").status).to eq("not_started")
  end

  it "makes a prerequisite reopen wait for a dependent step that starts first and then refuses it" do
    step("prep_tax_checks").update_columns(status: "done", completed_at: Time.current)
    holding, release, started = Array.new(3) { Queue.new }

    starter = holder(holding, release) { transition("drop_tax_checks", "in_progress") }
    pop(holding)
    reopener = contender(started) { transition("prep_tax_checks", "in_progress") }
    wait_for_lock_wait(pop(started))
    release << true

    expect(outcome(starter)).to have_attributes(step_key: "drop_tax_checks", status: "in_progress")
    expect(outcome(reopener)).to be_a(FulfillmentSteps::TransitionService::Invalid)
    expect(outcome(reopener).message).to start_with("Reopen “Drop FIT/GRT checks (Treasurer of Guam)” first")
    expect(step("prep_tax_checks").status).to eq("done")
  end
end
