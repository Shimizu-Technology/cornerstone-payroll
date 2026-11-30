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
        RemittanceSettlementApplication.where(company: @company).delete_all
        with_cleanup_trigger_disabled(connection, "remittance_settlements", "remittance_evidence_supersede_only") do
          RemittanceSettlement.where(company: @company).delete_all
        end
        PayrollLiabilityEntry.where(company: @company).delete_all
        PayrollLiabilityPosting.where(company: @company).delete_all
        NonEmployeeCheck.where(company: @company).delete_all
        with_cleanup_trigger_disabled(connection, "company_module_switches", "company_module_switches_close_once") do
          CompanyModuleSwitch.where(company: @company).delete_all
        end
        PayPeriod.where(company: @company).delete_all
        AuditLog.where(company: @company).delete_all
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

  def worker(&block)
    queue = Queue.new
    thread = Thread.new do
      TenantScope.with_company(@company.id) do
        queue << pool.with_connection { |connection| connection.select_value("SELECT pg_backend_pid()") }
        block.call
      end
    end
    @workers << thread
    [ thread, Timeout.timeout(10) { queue.pop } ]
  end

  def wait_until_blocked(waiter, holder)
    Timeout.timeout(10) do
      pool.with_connection do |connection|
        until connection.select_value("SELECT #{Integer(holder)} = ANY(pg_blocking_pids(#{Integer(waiter)}))")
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

  it "lets an allocation wait for the atomic void and then reserve the released balance" do
    recorded = record.applications.active.sole.non_employee_check
    draft = create(:non_employee_check, company: @company, payable_to: "Treasurer of Guam",
      amount: 100)
    audited = pause_before_audit("non_employee_checks#void_payment_record")
    voider, holder = worker do
      RemittanceSettlements::VoidPaymentRecord.call(payment: recorded, actor: @actor,
        reason: "Correct allocation", released_reason: "bookkeeping_reallocation")
    end
    Timeout.timeout(10) { audited.pop }
    allocator, waiter = worker do
      PayrollLiabilityCheckAllocationService.allocate!(non_employee_check: draft, entry_ids: [ @entry.id ])
    end
    wait_until_blocked(waiter, holder)

    @release << true
    expect(Timeout.timeout(10) { voider.value }).to be(true)
    expect(Timeout.timeout(10) { allocator.value }.payroll_liability_check_allocations.sole.amount).to eq(100)
    expect(recorded.reload).to be_voided
  end

  it "serializes record, legacy allocation and void on the same company's liability" do
    earlier_payment = record(amount: "20").applications.active.sole.non_employee_check
    draft = create(:non_employee_check, company: @company, payable_to: "Treasurer of Guam", amount: 30)
    audited = pause_before_audit("remittance_settlements#recorded")
    writer, holder = worker { record(amount: "50", request_key: "second-settlement") }
    Timeout.timeout(10) { audited.pop }

    allocator, allocation_waiter = worker do
      PayrollLiabilityCheckAllocationService.allocate!(non_employee_check: draft, entry_ids: [ @entry.id ])
    end
    wait_until_blocked(allocation_waiter, holder)
    voider, = worker do
      RemittanceSettlements::VoidPaymentRecord.call(payment: earlier_payment, actor: @actor,
        reason: "Correct allocation", released_reason: "bookkeeping_reallocation")
    end
    @release << true

    expect(Timeout.timeout(10) { writer.value }.applications.active.sole.amount).to eq(50)
    expect(Timeout.timeout(10) { allocator.value }.payroll_liability_check_allocations.sole.amount).to eq(30)
    expect(Timeout.timeout(10) { voider.value }).to be(true)
    expect(earlier_payment.reload).to be_voided
  end
end
