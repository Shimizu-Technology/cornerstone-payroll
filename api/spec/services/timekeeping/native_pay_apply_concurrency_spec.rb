# frozen_string_literal: true

require "rails_helper"
require "timeout"

RSpec.describe "Timekeeping::NativePayApply concurrency", :postgres_concurrency, type: :service do
  include NativeTimePayFixture
  include ActiveSupport::Testing::TimeHelpers

  self.use_transactional_tests = false

  let!(:verification_tables) { ensure_verified_test_tax_years(2026) }
  let!(:organization) { create(:organization, name: "Native Pay Concurrency #{SecureRandom.hex(4)}") }
  let!(:company) { native_pay_company!(organization: organization) }
  let!(:admin) { create(:user, role: :org_admin, organization: organization, company: company, name: "Concurrency Admin") }
  let!(:setup) { native_pay_setup!(company, admin) }
  let!(:employee) { native_pay_employee!(company, admin, setup[:group], first_name: "Kai") }

  before do
    travel_to Time.find_zone!("Pacific/Guam").local(2026, 12, 20, 9)
    approved_native_shifts!(company: company, employee: employee, admin: admin, setup: setup,
      dates: (7..11).map { |day| Date.new(2026, 12, day) })
    authorize_native_pay!(company, admin)
  end

  after do
    travel_back
    cleanup!
    verification_tables.each(&:destroy!)
  end

  it "applies once when two requests race, replaying the second whether or not it reuses the key" do
    period = native_pay_period!(company)
    digest = project_native_time!(company, admin, period).dig("manifest", "manifest_digest")

    [ %w[race-key-one race-key-two], %w[race-key-same race-key-same] ].each do |keys|
      barrier = Queue.new
      threads = keys.map do |key|
        Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            barrier.pop
            [ :ok, apply_native_time!(PayPeriod.find(period.id), User.find(admin.id), digest: digest, key: key) ]
          rescue StandardError => e
            [ :error, e ]
          end
        end
      end
      2.times { barrier << true }
      outcomes = threads.map { |thread| Timeout.timeout(30) { thread.value } }

      expect(outcomes.map(&:first)).to eq(%i[ok ok]), outcomes.inspect
      expect(outcomes.map { |_, result| result.application.id }.uniq.size).to eq(1)
    end

    TenantScope.with_company(company.id) do
      expect(NativeTimePayApplication.where(pay_period_id: period.id).count).to eq(1)
      item = PayrollItem.find_by!(pay_period_id: period.id, employee_id: employee.id)
      expect(item.hours_worked.to_d).to eq(40)
      expect(item.payroll_time_allocations.native_clock.count).to eq(5)
    end
  end

  it "makes a manual write that waited on an apply see the Payroll time owner and keep its hours" do
    period = native_pay_period!(company)
    digest = project_native_time!(company, admin, period).dig("manifest", "manifest_digest")
    paused = Queue.new
    release = Queue.new
    allow(NativeTimePayApplication).to receive(:create!).and_wrap_original do |original, **attributes|
      paused << true
      release.pop(timeout: 10)
      original.call(**attributes)
    end

    applier = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        [ :ok, apply_native_time!(PayPeriod.find(period.id), User.find(admin.id), digest: digest, key: "apply-vs-manual") ]
      rescue StandardError => e
        [ :error, e ]
      end
    end
    Timeout.timeout(15) { paused.pop }

    writer_pid = Queue.new
    writer = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        writer_pid << ActiveRecord::Base.connection.select_value("SELECT pg_backend_pid()")
        TenantScope.with_company(company.id) do
          locked_period = PayPeriod.find(period.id)
          locked_period.with_financial_lock do
            item = locked_period.payroll_items.lock.find_or_initialize_by(employee_id: employee.id)
            item.assign_attributes(company_id: company.id, employment_type: "hourly", pay_rate: 20)
            HoursSources::Write.new(actor: User.find(admin.id), choices: {}, operation: "manual").accept?(item, source: "manual")
            item.hours_worked = 12
            item.save!
          end
        end
        [ :ok, :manual ]
      rescue StandardError => e
        [ :error, e ]
      end
    end
    wait_for_database_lock!(Timeout.timeout(5) { writer_pid.pop })
    expect(writer.join(0.2)).to be_nil
    release << true

    apply_outcome = Timeout.timeout(30) { applier.value }
    write_outcome = Timeout.timeout(30) { writer.value }
    expect(apply_outcome.first).to eq(:ok), apply_outcome.inspect
    expect(write_outcome.first).to eq(:error)
    expect(write_outcome.last).to be_a(HoursSources::Write::Conflict)
    expect(write_outcome.last.details).to include(can_replace: false)

    TenantScope.with_company(company.id) do
      item = PayrollItem.find_by!(pay_period_id: period.id, employee_id: employee.id)
      expect(item).to have_attributes(hours_source_key: "payroll_time")
      expect(item.hours_worked.to_d).to eq(40)
      expect(NativeTimePayApplication.where(pay_period_id: period.id).count).to eq(1)
    end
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

  # Removes only this example's rows. Triggers and foreign keys are off for the
  # cleanup statement so append-only evidence can be cleared from the test DB.
  def cleanup!
    connection = ActiveRecord::Base.connection
    company_tables = connection.select_values(<<~SQL)
      SELECT table_name FROM information_schema.columns
      WHERE table_schema = current_schema() AND column_name = 'company_id'
        AND table_name NOT IN ('companies', 'users') AND table_name NOT LIKE 'pg_%'
    SQL
    item_ids = connection.select_values("SELECT id FROM payroll_items WHERE company_id = #{company.id}")
    item_tables = connection.select_values(<<~SQL)
      SELECT table_name FROM information_schema.columns
      WHERE table_schema = current_schema() AND column_name = 'payroll_item_id'
    SQL
    employee_tables = connection.select_values(<<~SQL)
      SELECT table_name FROM information_schema.columns
      WHERE table_schema = current_schema() AND column_name = 'employee_id' AND table_name <> 'employees'
    SQL
    employee_ids = connection.select_values("SELECT id FROM employees WHERE company_id = #{company.id}")
    user_ids = User.where(organization_id: organization.id).pluck(:id)
    TenantScope.as_system(reason: "Clean native pay concurrency fixtures") do
      connection.transaction do
        connection.execute("SET LOCAL session_replication_role = 'replica'")
        item_tables.each { |table| connection.execute("DELETE FROM #{table} WHERE payroll_item_id IN (#{item_ids.join(',')})") } if item_ids.any?
        if employee_ids.any?
          employee_tables.each { |table| connection.execute("DELETE FROM #{table} WHERE employee_id IN (#{employee_ids.join(',')})") }
        end
        company_tables.each { |table| connection.execute("DELETE FROM #{table} WHERE company_id = #{company.id}") }
        connection.execute("DELETE FROM user_sessions WHERE user_id IN (#{user_ids.join(',')})") if user_ids.any?
        connection.execute("DELETE FROM users WHERE id IN (#{user_ids.join(',')})") if user_ids.any?
        connection.execute("DELETE FROM companies WHERE id = #{company.id}")
        # The organization's default book has no company, so no company table sweep reaches it.
        connection.execute("DELETE FROM finance_books WHERE organization_id = #{organization.id}")
        connection.execute("DELETE FROM organizations WHERE id = #{organization.id}")
      end
    end
  end
end
