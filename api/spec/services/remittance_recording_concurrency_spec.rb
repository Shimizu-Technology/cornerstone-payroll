# frozen_string_literal: true

require "rails_helper"
require "timeout"

RSpec.describe "Remittance recording locks", :postgres_concurrency do
  self.use_transactional_tests = false

  let(:key) { RemittanceSettlement::SWITCH_KEY }
  let(:pool) { ActiveRecord::Base.connection_pool }

  before do
    @company = create(:company)
    @actor = create(:user, company: @company)
    @period = create(:pay_period, :committed, company: @company)
    @activation = ModuleSwitch.turn_on!(@company, key, actor: @actor, expected_id: nil,
      checks: { "payer" => "Synthetic approval" })
    posting = PayrollLiabilityPosting.create!(company: @company, pay_period: @period, posting_type: "commit",
      liability_date: @period.pay_date, posted_at: Time.current, idempotency_key: "r2-lock-spec:#{@company.id}")
    @entry = posting.entries.create!(company: @company, category: "guam_income_tax_withheld",
      authority: PayrollLiabilityPostingService::GUAM_DRT, amount: 100, component_key: "guam_income_tax_withheld")
    @workers = []
    @release = Queue.new
  end

  after do
    @release << true if @release
    @workers&.each { |worker| Timeout.timeout(10) { worker.join } }
    next unless @company

    pool.with_connection do |connection|
      connection.transaction do
        PayrollLiabilityCheckAllocation.where(company: @company).delete_all
        CheckReconciliationEvent.where(company: @company).delete_all
        with_cleanup_trigger_disabled(connection, "remittance_settlement_applications", "remittance_applications_release_only") do
          RemittanceSettlementApplication.where(company: @company).delete_all
        end
        with_cleanup_trigger_disabled(connection, "remittance_settlements", "remittance_settlements_supersede_only") do
          RemittanceSettlement.where(company: @company).delete_all
        end
        PayrollLiabilityEntry.where(company: @company).delete_all
        PayrollLiabilityPosting.where(company: @company).delete_all
        NonEmployeeCheck.where(company: @company).delete_all
        with_cleanup_trigger_disabled(connection, "company_module_switches", "company_module_switches_close_once") do
          CompanyModuleSwitch.where(company: @company).delete_all
        end
        PayPeriod.where(company: @company).delete_all
        with_audit_log_owner_escape_hatch { AuditLog.where(company: @company).delete_all }
        User.where(company: @company).delete_all
        Company.where(id: @company.id).delete_all
        Organization.where(id: @company.organization_id).delete_all
      end
    end
  end

  def with_cleanup_trigger_disabled(connection, table, trigger)
    exists = connection.select_value(<<~SQL)
      SELECT EXISTS (
        SELECT 1 FROM pg_trigger WHERE tgrelid = #{connection.quote(table)}::regclass
          AND tgname = #{connection.quote(trigger)}
      )
    SQL
    return yield unless exists

    table = connection.quote_table_name(table)
    trigger = connection.quote_column_name(trigger)
    connection.execute("ALTER TABLE #{table} DISABLE TRIGGER #{trigger}")
    yield
    connection.execute("ALTER TABLE #{table} ENABLE TRIGGER #{trigger}")
  end

  def record(amount: "100", request_key: "r2-lock-spec")
    RemittanceSettlements::RecordRemittanceService.new(company: @company, actor: @actor, evidence: {
      authority: @entry.authority, payer: "client", payer_name: "Example payer", amount:,
      settled_on: "2026-08-20", method: "ach", reference: "SYNTHETIC-LOCK", evidence_kind: "reference_only",
      idempotency_key: request_key,
      intended_allocation: [ { pay_period_id: @period.id, category: @entry.category, amount: } ]
    }).call.settlement
  end

  def worker(request: false, &block)
    queue = Queue.new
    thread = Thread.new do
      if request
        pool.with_connection do |connection|
          queue << connection.select_value("SELECT pg_backend_pid()")
          block.call
        end
      else
        TenantScope.with_company(@company.id) do
          queue << pool.with_connection { |connection| connection.select_value("SELECT pg_backend_pid()") }
          block.call
        end
      end
    end
    @workers << thread
    [ thread, Timeout.timeout(10) { queue.pop } ]
  end

  def wait_until_blocked(waiter, *holders)
    Timeout.timeout(10) do
      pool.with_connection do |connection|
        until connection.select_value("SELECT ARRAY[#{holders.map { |id| Integer(id) }.join(", ")}] && pg_blocking_pids(#{Integer(waiter)})")
          sleep 0.01
        end
      end
    end
  end

  def pause_before_audit(action)
    reached = Queue.new
    allow(AuditLog).to receive(:record!).and_wrap_original do |original, **args|
      if args[:action] == action
        reached << true
        Timeout.timeout(10) { @release.pop }
      end
      original.call(**args)
    end
    reached
  end

  it "lets a writer with the activation lock finish before switch-off" do
    audited = pause_before_audit("remittance_settlements#recorded")
    writer, holder = worker { record }
    Timeout.timeout(10) { audited.pop }
    closer, waiter = worker do
      ModuleSwitch.turn_off!(@company, key, actor: @actor, expected_id: @activation.id, reason: "Pause recording")
    end
    wait_until_blocked(waiter, holder)

    @release << true
    expect(Timeout.timeout(10) { writer.value }.applications.active.sole.amount).to eq(100)
    expect(Timeout.timeout(10) { closer.value }.turned_off_at).to be_present
    expect { record }.to raise_error(ModuleSwitch::Off)
  end

  def generate_fit
    session = ActionDispatch::Integration::Session.new(Rails.application)
    session.post("/api/v1/admin/pay_periods/#{@period.id}/generate_fit_check")
    [ session.response.status, JSON.parse(session.response.body) ]
  end

  def allow_fit_request
    allow_any_instance_of(Api::V1::Admin::PayPeriodsController).to receive(:current_company_id).and_return(@company.id)
    allow_any_instance_of(Api::V1::Admin::PayPeriodsController).to receive(:current_user).and_return(@actor)
  end

  it "makes Prepare payment and Generate FIT wait for reallocation, then refuses both" do
    allow_fit_request
    recorded = record.applications.active.sole.non_employee_check
    draft = create(:non_employee_check, company: @company, payable_to: "Treasurer of Guam", amount: 100)
    original = [ NonEmployeeCheck.count, @company.reload.next_check_number ]
    audited = pause_before_audit("non_employee_checks#void_payment_record")
    voider, holder = worker do
      RemittanceSettlements::VoidPaymentRecord.call(payment: recorded, actor: @actor,
        reason: "Correct allocation", released_reason: "bookkeeping_reallocation")
    end
    Timeout.timeout(10) { audited.pop }
    allocator, waiter = worker do
      PayrollLiabilityCheckAllocationService.allocate!(non_employee_check: draft, entry_ids: [ @entry.id ])
    rescue PayrollLiabilityCheckAllocationService::Error => error
      error.message
    end
    wait_until_blocked(waiter, holder)
    generator, generator_pid = worker(request: true) { generate_fit }
    wait_until_blocked(generator_pid, holder, waiter)

    @release << true
    expect(Timeout.timeout(10) { voider.value }).to be(true)
    expect(Timeout.timeout(10) { allocator.value }).to include("proof is unresolved")
    expect(Timeout.timeout(10) { generator.value }).to match([ 422, { "error" => a_string_matching(/proof is unresolved/) } ])
    expect(recorded.reload).to be_voided
    expect([ NonEmployeeCheck.count, @company.reload.next_check_number ]).to eq(original)
  end

  it "makes Generate FIT wait for Record payment and then acknowledges settlement coverage" do
    allow_fit_request
    number = @company.reload.next_check_number
    audited = pause_before_audit("remittance_settlements#recorded")
    writer, holder = worker { record }
    Timeout.timeout(10) { audited.pop }

    generator, waiter = worker(request: true) { generate_fit }
    wait_until_blocked(waiter, holder)
    @release << true

    expect(Timeout.timeout(10) { writer.value }.applications.active.sole.amount).to eq(100)
    expect(Timeout.timeout(10) { generator.value }).to match([ 200, hash_including("message" => a_string_matching(/No check needed/)) ])
    expect(@company.reload.next_check_number).to eq(number)
    expect(NonEmployeeCheck.where(company: @company).count).to eq(1)
  end

  it "locks the company before the reconciliation source so a concurrent void can finish" do
    draft = create(:non_employee_check, :with_check_number, company: @company, pay_period: @period)
    draft.mark_printed!
    draft.mark_paid!(actor: @actor, payment_date: "2026-08-20")
    has_company = Queue.new
    voider, holder = worker do
      Company.transaction do
        Company.lock.find(@company.id)
        has_company << true
        Timeout.timeout(10) { @release.pop }
        RemittanceSettlements::VoidPaymentRecord.call(payment: draft, actor: @actor, reason: "Never mailed",
          released_reason: nil)
      end
    end
    Timeout.timeout(10) { has_company.pop }
    reconciler, waiter = worker do
      CheckReconciliationEventService.new(company: @company, actor: @actor, attributes: {
        source_type: "non_employee_check", source_id: draft.id, event_type: "cleared", effective_on: "2026-08-21",
        evidence_type: "bank_statement", evidence_reference: "Synthetic statement", idempotency_key: "clear-test"
      }).call
    rescue CheckReconciliationEventService::Error => error
      error.message
    end
    wait_until_blocked(waiter, holder)
    @release << true

    expect(Timeout.timeout(10) { voider.value }).to be(false)
    expect(Timeout.timeout(10) { reconciler.value }).to include("Only an issued check")
    expect(draft.reload).to be_voided
    expect(draft.check_reconciliation_events).to be_empty
  end
end
