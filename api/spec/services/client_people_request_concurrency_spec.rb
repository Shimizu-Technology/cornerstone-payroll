# frozen_string_literal: true

require "rails_helper"
require "timeout"

# Piece 2b: approving a client's leaving or raise takes Company, PayPeriod,
# Employee in that order, so two approvals at once, or an approval racing a
# payroll calculation, wait for each other instead of deadlocking, and the
# change is applied once.
RSpec.describe "Approving client people requests concurrently", :postgres_concurrency do
  include ActiveSupport::Testing::TimeHelpers

  self.use_transactional_tests = false

  let!(:company) { create(:company, name: "Race Kitchen #{SecureRandom.hex(4)}") }
  let!(:department) { create(:department, company: company) }
  let!(:requester) do
    create(:user, company: company, organization: company.organization, role: "client", name: "Emma Harbor",
      email: "emma.#{company.id}@example.test").tap { |user| CompanyAssignment.create!(user: user, company: company) }
  end
  let!(:staff) do
    create(:user, company: company, organization: company.organization, role: "manager", name: "Pat Staff",
      email: "pat.#{company.id}@example.test").tap { |user| CompanyAssignment.create!(user: user, company: company) }
  end
  let!(:employee) do
    create(:employee, :hourly, company: company, department: department, first_name: "Mia", last_name: "Cruz",
      pay_rate: 15, hire_date: Date.new(2026, 1, 5))
  end

  around do |example|
    travel_to(Time.zone.parse("2026-12-28 12:00:00 +10:00")) { example.run }
  end

  after do
    ApplicationRecord.transaction do
      connection = ApplicationRecord.connection
      connection.execute("SET LOCAL session_replication_role = replica")
      item_ids = PayrollItem.where(company_id: company.id).select(:id)
      PayrollItemEarning.where(payroll_item_id: item_ids).delete_all
      PayrollItemDeduction.where(payroll_item_id: item_ids).delete_all
      tables = connection.select_values(<<~SQL.squish)
        SELECT table_name FROM information_schema.columns
        WHERE table_schema = 'public' AND column_name = 'company_id' AND table_name <> 'companies'
      SQL
      tables.each { |table| connection.execute("DELETE FROM #{connection.quote_table_name(table)} WHERE company_id = #{Integer(company.id)}") }
      User.where(organization_id: company.organization_id).delete_all
      Company.where(id: company.id).delete_all
      Organization.where(id: company.organization_id).delete_all
    end
  end

  def ask!(kind, date)
    ClientPeopleRequest.new(employee: Employee.find(employee.id), actor: requester, company: company,
      attributes: { kind: kind, requested_effective_on: date.iso8601, pay_rate: "18" }).then do |service|
      ApplicationRecord.transaction do
        Company.lock.find(company.id)
        service.create!
      end
    end
  end

  def in_thread(ready = nil)
    Thread.new do
      ApplicationRecord.connection_pool.with_connection do |connection|
        ready&.<<(connection.raw_connection.backend_pid)
        yield
      rescue StandardError => error
        error
      end
    end
  end

  # holder_pid nil: blocked by anyone (a second waiter on a row queues behind
  # the first waiter, not the holder).
  def wait_until_blocked(waiter_pid, holder_pid = nil)
    check = holder_pid ? "#{Integer(holder_pid)} = ANY(pg_blocking_pids(#{Integer(waiter_pid)}))" :
      "cardinality(pg_blocking_pids(#{Integer(waiter_pid)})) > 0"
    Timeout.timeout(10) do
      sleep 0.01 until ApplicationRecord.connection.select_value("SELECT #{check}")
    end
  end

  it "applies a leaving once when two staff approve it at the same moment" do
    request = ask!("termination", Date.new(2026, 12, 18))
    hold_ready = Queue.new
    held = Queue.new
    release = Queue.new
    # Hold the Company lock so both approvals line up behind it.
    holder = in_thread(hold_ready) do
      ApplicationRecord.transaction do
        Company.lock.find(company.id)
        held << true
        Timeout.timeout(10) { release.pop }
      end
      :held
    end
    holder_pid = Timeout.timeout(10) { hold_ready.pop }
    # Start the approvals only once the holder really has the lock.
    Timeout.timeout(10) { held.pop }
    approval_pids = Queue.new
    approvals = 2.times.map do
      in_thread(approval_pids) do
        EmployeeChangeRequest.find(request.id).apply!(actor: User.find(staff.id))
        :approved
      end
    end
    2.times.map { Timeout.timeout(10) { approval_pids.pop } }.each { |pid| wait_until_blocked(pid) }
    expect(holder_pid).to be_present
    release << true

    results = approvals.map { |thread| thread.join(20)&.value || :stuck }
    expect(holder.join(10)&.value).to eq(:held)
    expect(results).to include(:approved)
    expect(results.count(:approved)).to eq(1)
    refused = results.find { |result| result != :approved }
    expect(refused).to be_a(ActiveRecord::RecordInvalid)
    expect(EmployeeStatusEvent.where(employee_id: employee.id, event_type: "terminated").count).to eq(1)
    expect(request.reload).to be_approved
  end

  it "waits for a payroll calculation that holds the run and then the worker, instead of deadlocking" do
    period = create(:pay_period, company: company, start_date: Date.new(2026, 12, 20), end_date: Date.new(2027, 1, 2),
      pay_date: Date.new(2027, 1, 7), status: "calculated")
    create(:payroll_item, company: company, pay_period: period, employee: employee)
    request = ask!("termination", Date.new(2026, 12, 18))

    calc_ready = Queue.new
    calc_locked = Queue.new
    go_on = Queue.new
    # A calculation's order: the run, then the worker on it.
    calculation = in_thread(calc_ready) do
      ApplicationRecord.transaction do
        PayPeriod.lock.find(period.id)
        calc_locked << true
        Timeout.timeout(10) { go_on.pop }
        Employee.lock.find(employee.id)
      end
      :calculated
    end
    calc_pid = Timeout.timeout(10) { calc_ready.pop }
    # Start the approval only once the calculation really holds its locks.
    Timeout.timeout(10) { calc_locked.pop }
    approval_ready = Queue.new
    approval = in_thread(approval_ready) do
      EmployeeChangeRequest.find(request.id).apply!(actor: User.find(staff.id))
      :approved
    end
    # The approval reaches the run's lock (Company, PayPeriod) before it ever
    # touches the worker's row, so the calculation can finish.
    wait_until_blocked(Timeout.timeout(10) { approval_ready.pop }, calc_pid)
    go_on << true

    expect(calculation.join(20)&.value).to eq(:calculated)
    expect(approval.join(20)&.value).to eq(:approved)
    expect(Employee.find(employee.id)).to have_attributes(status: "terminated", termination_date: Date.new(2026, 12, 18))
  end

  it "applies a raise once while the payroll it changes is being calculated" do
    period = create(:pay_period, company: company, start_date: Date.new(2026, 12, 15), end_date: Date.new(2026, 12, 28),
      pay_date: Date.new(2027, 1, 2), status: "calculated")
    item = create(:payroll_item, company: company, pay_period: period, employee: employee, pay_rate: 15)
    request = ask!("raise", Date.new(2026, 12, 15))

    calc_ready = Queue.new
    calc_locked = Queue.new
    go_on = Queue.new
    # A calculation takes Company first, then the run, then saves the item.
    calculation = in_thread(calc_ready) do
      ApplicationRecord.transaction do
        Company.lock.find(company.id)
        PayPeriod.lock.find(period.id)
        calc_locked << true
        Timeout.timeout(10) { go_on.pop }
        PayrollItem.lock.find(item.id).update_columns(updated_at: Time.current)
      end
      :calculated
    end
    calc_pid = Timeout.timeout(10) { calc_ready.pop }
    # Start the approval only once the calculation really holds its locks.
    Timeout.timeout(10) { calc_locked.pop }
    approval_ready = Queue.new
    approval = in_thread(approval_ready) do
      EmployeeChangeRequest.find(request.id).apply!(actor: User.find(staff.id))
      :approved
    end
    wait_until_blocked(Timeout.timeout(10) { approval_ready.pop }, calc_pid)
    go_on << true

    expect(calculation.join(20)&.value).to eq(:calculated)
    expect(approval.join(20)&.value).to eq(:approved)
    expect(EmployeeCompensationChange.where(employee_id: employee.id, effective_on: Date.new(2026, 12, 15)).count).to eq(1)
    # The calculation finished first, so its result is marked to calculate again.
    expect(PayrollCompensationImpact.recalculation_required?(item.reload)).to be(true)
  end
end
