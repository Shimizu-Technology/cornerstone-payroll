# frozen_string_literal: true

require "rails_helper"
require "timeout"

# p2.33: two voids of one person's corrections at once. A void checks that
# its correction is the last change to the year under the company lock, so
# the other void waits for it and then sees its finished result.
RSpec.describe "Concurrent correction voids", :postgres_concurrency do
  self.use_transactional_tests = false

  let!(:tax_table) { create(:tax_table, tax_year: 2026, ss_wage_base: 184_500) }
  let!(:company) { create(:company, auto_create_fit_check: false) }
  let!(:employee) { create(:employee, company: company, department: create(:department, company: company), pay_rate: 15) }
  let!(:actor) { create(:user, company: company, role: "admin") }
  let!(:original) do
    period = create(:pay_period, :committed, company: company, start_date: Date.new(2026, 5, 18),
      end_date: Date.new(2026, 5, 31), pay_date: Date.new(2026, 6, 5))
    item = period.payroll_items.build(employee: employee, company: company, employment_type: "hourly", pay_rate: 15,
      hours_worked: 0, bonus: 1_000)
    PayrollCalculator.for(employee, item).calculate
    item.save!
    employee.ytd_totals_for(2026).add_payroll_item!(item)
    CompanyYtdTotal.find_or_create_by!(company: company, year: 2026).add_payroll_item!(item)
    item
  end

  # A disposable namespace keeps the append-only evidence a void writes out of
  # the shared test schema.
  around do |example|
    @workers = []
    connection = ApplicationRecord.connection
    original_search_path = connection.schema_search_path
    schema = "correction_void_race_#{SecureRandom.hex(8)}"
    connection.execute("CREATE SCHEMA #{schema}")
    connection.schema_search_path = schema
    connection.schema_cache.clear!
    load Rails.root.join("db/schema.rb")
    example.run
  ensure
    @workers.each { |worker| worker.join(60) }
    connection.schema_search_path = original_search_path
    connection.schema_cache.clear!
    raise Timeout::Error, "Void workers did not stop; retained schema #{schema}" if @workers.any?(&:alive?)

    SpecSchemaCleanup.drop_schema_cascade!(connection, schema) if schema
  end

  def correct!(bonus, date)
    IssueCorrectivePaycheckService.issue!(original_pay_period: original.pay_period, employee: employee,
      corrected_inputs: { bonus: bonus }, pay_date: date, reason: "Verified corrected amount", actor: actor).first
  end

  def figures
    ledger = EmployeeYearFicaContext.reportable_items(employee: employee, year: 2026)
    [ %i[gross_pay net_pay bonus social_security_taxable_wages medicare_taxable_wages social_security_tax medicare_tax]
      .to_h { |field| [ field, ledger.sum(field).to_d ] },
      employee.ytd_totals_for(2026).reload.attributes.except("id", "created_at", "updated_at", "lock_version") ]
  end

  def void_in_thread(pay_period_id, schema, pause:)
    Thread.new do
      ApplicationRecord.connection_pool.with_connection do |connection|
        connection.schema_search_path = schema
        connection.execute("SET statement_timeout TO '60s'")
        Thread.current[:backend_pid] = connection.select_value("SELECT pg_backend_pid()")
        Thread.current[:pause_void] = pause
        PayPeriodCorrectionService.void!(authorization: AdminOverrideService.const_get(:ROLLBACK_AUTHORIZATION),
          pay_period: PayPeriod.find(pay_period_id), actor: User.find(actor.id), reason: "Reverse this correction",
          acknowledge_later_runs: true)
        :voided
      end
    end
  end

  it "makes the earlier correction's void wait for the later one's, then puts the year back" do
    before = figures
    first = correct!(1_200, "2026-06-12")
    second = correct!(1_300, "2026-06-19")
    locked, release = Queue.new, Queue.new
    allow_any_instance_of(PayrollRevisionPaymentPreflight).to receive(:call).and_wrap_original do |call, *args, **options|
      result = call.call(*args, **options)
      if Thread.current[:pause_void]
        Thread.current[:pause_void] = false
        locked << true
        Timeout.timeout(60) { release.pop }
      end
      result
    end
    schema = ApplicationRecord.connection.schema_search_path

    @workers << (later = void_in_thread(second.id, schema, pause: true))
    Timeout.timeout(60) { locked.pop }
    @workers << (earlier = void_in_thread(first.id, schema, pause: false))
    # The later void holds the company lock after its check; the earlier one
    # waits on it instead of seeing the later correction mid-void.
    Timeout.timeout(30) do
      sleep 0.05 until earlier[:backend_pid] &&
        ApplicationRecord.connection.select_value("SELECT wait_event_type FROM pg_stat_activity WHERE pid = #{earlier[:backend_pid].to_i}") == "Lock"
    end
    expect(PayPeriod.find(first.id)).not_to be_voided
    release << true

    expect([ later.value, earlier.value ]).to eq(%i[voided voided])
    expect([ first, second ].map { |period| period.reload.voided? }).to eq([ true, true ])
    expect(figures).to eq(before)
  ensure
    release << true if release
  end
end
