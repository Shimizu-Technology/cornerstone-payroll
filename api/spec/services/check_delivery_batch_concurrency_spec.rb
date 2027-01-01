# frozen_string_literal: true

require "rails_helper"
require "timeout"

# Two people record the same checks at once. The batch holds each check's row
# lock until it commits, so the other request waits and then finds the check
# already issued: exactly one delivered event per check.
RSpec.describe CheckDeliveryBatch, :postgres_concurrency do
  self.use_transactional_tests = false

  let!(:verification_tables) { ensure_verified_test_tax_years(2026) }
  let!(:organization) { create(:organization, name: "Delivery Concurrency #{SecureRandom.hex(4)}") }
  let!(:company) { create(:company, organization: organization, next_check_number: 5000, check_stock_type: "bottom_check") }
  let!(:admin) { create(:user, company: company, organization: organization, role: "admin", name: "Delivery Admin") }
  let!(:pay_period) do
    create(:pay_period, :committed, company: company,
      start_date: Date.new(2026, 3, 1), end_date: Date.new(2026, 3, 14), pay_date: Date.new(2026, 3, 19))
  end
  let!(:department) { create(:department, company: company) }
  let!(:items) do
    %w[5000 5001 5002].map do |number|
      create(:payroll_item, :with_check, pay_period: pay_period, employee: create(:employee, company: company, department: department),
        check_number: number, net_pay: 500, gross_pay: 600, total_deductions: 100).tap { |item| item.mark_printed!(user: admin) }
    end
  end
  let(:handoff) { { delivered_on: "2026-03-19", delivery_method: "hand_delivery", attestation: true } }

  after do
    cleanup!
  ensure
    verification_tables.each(&:destroy!)
  end

  # With the same per-check activity entry the controller writes, a
  # company-scoped insert made while the batch holds check rows.
  def batch(*records)
    user = User.find(admin.id)
    CheckDeliveryBatch.new(pay_period: PayPeriod.find(pay_period.id), user: user,
      checks: records.map { |item| { payroll_item_id: item.id, check_number: item.check_number, net_pay: item.net_pay.to_s, fingerprint: PayrollItem.find(item.id).issue_fingerprint } }, **handoff,
      on_recorded: lambda do |item|
        AuditLog.record!(user: user, organization_id: organization.id, company_id: company.id, action: "checks#mark_delivered",
          record_type: "checks", subject_name: item.employee&.full_name, metadata: { payroll_item_id: item.id, pay_period_id: pay_period.id })
      end).call
  end

  # Runs the first batch until it has recorded `hold_item` (its row lock held,
  # not yet committed), starts the second request, proves it waits on that
  # lock, then lets the first commit.
  def overlap(first:, hold_item:, second:, pause_after: :deliver_locked!)
    paused = Queue.new
    resume = Queue.new
    second_pid = Queue.new
    results = Queue.new
    holder = nil
    allow_any_instance_of(PayrollItem).to receive(pause_after).and_wrap_original do |original, **kwargs|
      outcome = original.call(**kwargs)
      if Thread.current[:delivery_holder] && original.receiver.id == hold_item.id
        paused << true
        resume.pop
      end
      outcome
    end

    holder = Thread.new do
      Thread.current[:delivery_holder] = true
      ActiveRecord::Base.connection_pool.with_connection do
        results << [ :first, TenantScope.with_company(company.id) { first.call } ]
      rescue StandardError => e
        results << [ :first, e ]
      end
    end
    waiter = nil
    begin
      Timeout.timeout(30) { paused.pop }
      waiter = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          second_pid << ActiveRecord::Base.connection.select_value("SELECT pg_backend_pid()")
          results << [ :second, TenantScope.with_company(company.id) { second.call } ]
        rescue StandardError => e
          results << [ :second, e ]
        end
      end
      wait_for_database_lock!(Timeout.timeout(30) { second_pid.pop })
    ensure
      resume << true
      [ holder, waiter ].compact.each { |thread| Timeout.timeout(30) { thread.join } }
    end
    2.times.map { results.pop }.to_h
  end

  it "doesn't deadlock with a check-number correction that locks the company first" do
    first, second, = items
    outcome = overlap(
      first: -> { batch(first, second) },
      hold_item: first,
      second: -> { CheckNumberCorrectionService.new(payroll_item: PayrollItem.find(first.id), new_check_number: "5100", actor: User.find(admin.id)).call }
    )

    expect(outcome.values.grep(ActiveRecord::Deadlocked)).to be_empty
    expect(outcome[:first]).to be_a(CheckDeliveryBatch::Result)
    expect(outcome[:first].recorded.size).to eq(2)
    expect(deliveries_per_item).to eq([ 1, 1, 0 ])
    expect(AuditLog.where(company_id: company.id, action: "checks#mark_delivered").count).to eq(2)
  end

  it "doesn't deadlock bulk printing with a batch delivery of the same checks" do
    first, second = 2.times.map do |index|
      create(:payroll_item, :with_check, pay_period: pay_period, employee: create(:employee, company: company, department: department),
        check_number: (5200 + index).to_s, net_pay: 400, gross_pay: 500, total_deductions: 100)
    end
    # Rewrite the first row so an unordered scan returns the second check first.
    TenantScope.with_company(company.id) { PayrollItem.where(id: first.id).update_all(updated_at: Time.current) }

    outcome = overlap(
      first: -> { PayrollItem.mark_all_printed!(PayPeriod.find(pay_period.id), user: User.find(admin.id)) },
      hold_item: second,
      second: -> { batch(first, second) },
      pause_after: :mark_printed!
    )

    expect(outcome.values.grep(ActiveRecord::Deadlocked)).to be_empty
    expect(outcome[:first]).to eq(2)
    expect(outcome[:second]).to be_a(CheckDeliveryBatch::Result)
    expect(CheckEvent.where(payroll_item_id: [ first.id, second.id ], event_type: "printed").count).to eq(2)
  end

  it "makes employee bulk printing take the company lock before any check" do
    unprinted = create(:payroll_item, :with_check, pay_period: pay_period, employee: create(:employee, company: company, department: department),
      check_number: "5300", net_pay: 400, gross_pay: 500, total_deductions: 100)

    expect_waits_on_company_lock(unprinted.id, PayrollItem) do
      PayrollItem.mark_all_printed!(PayPeriod.find(pay_period.id), user: User.find(admin.id))
    end
  end

  it "makes non-employee bulk printing take the company lock before any check" do
    tax_check = create(:non_employee_check, :with_check_number, company: company, payment_method: "check")

    expect_waits_on_company_lock(tax_check.id, NonEmployeeCheck) do
      NonEmployeeCheck.mark_all_printed!([ NonEmployeeCheck.find(tax_check.id) ])
    end
  end

  it "makes a batch PDF download take the company lock before it touches any check" do
    expect_waits_on_company_lock(items.first.id, PayrollItem) do
      PayrollItem.record_batch_download!(PayPeriod.find(pay_period.id), [ PayrollItem.find(items.first.id) ], user: User.find(admin.id))
    end
  end

  it "doesn't deadlock linking a duplicate standalone check with a delivery of the same paycheck" do
    item = PayrollItem.find(items.first.id)
    TenantScope.with_company(company.id) do
      item.mark_delivered!(user: admin, expected_check_number: item.check_number, expected_net_pay: item.net_pay,
        expected_fingerprint: item.issue_fingerprint, **handoff)
      approver = create(:user, company: company, organization: organization, role: "org_admin")
      CheckSupersessionRolloutApproval.create!(company: company, approved_by: approver,
        reason: "Approved for the supersession deadlock regression", approved_at: Time.current)
    end
    duplicate = create(:non_employee_check, :standalone, company: company, check_type: "other", payment_period_type: "none",
      tax_year: nil, tax_month: nil, payable_to: item.employee.full_name, amount: item.net_pay, check_number: item.check_number,
      printed_at: Time.current, payment_method: "check")
    paused = Queue.new
    resume = Queue.new
    # Pause the link after it holds both check rows, before it writes the link.
    allow_any_instance_of(NonEmployeeCheckSupersessionService).to receive(:ensure_authorized!).and_wrap_original do |original, **kwargs|
      original.call(**kwargs).tap do
        if kwargs[:lock] && Thread.current[:delivery_holder]
          paused << true
          resume.pop
        end
      end
    end

    outcome = run_overlapping(paused: paused, resume: resume,
      first: lambda do
        NonEmployeeCheckSupersessionService.new(check: NonEmployeeCheck.find(duplicate.id), actor: User.find(admin.id)).supersede!(
          payroll_item_id: item.id, reason: "Verified both records are the same physical paycheck", recipient_verified: true)
      end,
      second: -> { batch(item) })

    expect(outcome.values.grep(ActiveRecord::Deadlocked)).to be_empty
    expect(outcome[:first]).to be_a(NonEmployeeCheckSupersession)
    expect(outcome[:second]).to be_a(CheckDeliveryBatch::Result)
  end

  it "doesn't deadlock voiding a standalone payment while the client moves to another organization" do
    payment = create(:non_employee_check, :standalone, company: company, check_type: "other", payment_period_type: "none",
      tax_year: nil, tax_month: nil, payable_to: "Harbor Supply", amount: 120, check_number: "5400", payment_method: "check")
    paused = Queue.new
    resume = Queue.new
    # Pause the void once it holds its locks: before this fix, the company
    # alone; now the organization, the company and the pay period.
    allow_any_instance_of(NonEmployeeCheck).to receive(:void!).and_wrap_original do |original, **kwargs|
      if Thread.current[:delivery_holder]
        paused << true
        resume.pop
      end
      original.call(**kwargs)
    end
    slug = "moved-delivery-#{SecureRandom.hex(4)}"
    @moved_to_organization_ids = []

    outcome = run_overlapping(paused: paused, resume: resume,
      first: lambda do
        RemittanceSettlements::VoidPaymentRecord.call(payment: NonEmployeeCheck.find(payment.id), actor: User.find(admin.id),
          reason: "Printed on the wrong stock", released_reason: nil)
      end,
      second_scope: ->(&block) { TenantScope.as_system(reason: "Spec: company transfer", &block) },
      second: lambda do
        OrganizationCompanyTransfer.new(company: Company.find(company.id)).transfer!(
          name: "Moved Delivery Co", slug: slug, expected_source_organization_id: organization.id, actor: User.find(admin.id))
      rescue OrganizationCompanyTransfer::Conflict => e
        e
      ensure
        @moved_to_organization_ids.concat(Organization.unscoped.where(slug: slug).pluck(:id))
      end)

    expect(outcome.values.grep(ActiveRecord::Deadlocked)).to be_empty
    expect(outcome[:first]).to be(false)
    expect(NonEmployeeCheck.find(payment.id)).to be_voided
    expect(outcome[:second]).to be_a(Organization).or be_a(OrganizationCompanyTransfer::Conflict)
  end

  # Runs `first` until it pauses (a hook pushes to `paused` and waits on
  # `resume`), starts `second`, proves it waits on a database lock, then lets
  # `first` finish. `second` runs for the company unless second_scope says
  # otherwise.
  def run_overlapping(paused:, resume:, first:, second:, second_scope: nil)
    second_scope ||= ->(&block) { TenantScope.with_company(company.id, &block) }
    second_pid = Queue.new
    results = Queue.new
    holder = Thread.new do
      Thread.current[:delivery_holder] = true
      ActiveRecord::Base.connection_pool.with_connection do
        results << [ :first, TenantScope.with_company(company.id) { first.call } ]
      rescue StandardError => e
        results << [ :first, e ]
      end
    end
    waiter = nil
    begin
      Timeout.timeout(30) { paused.pop }
      waiter = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          second_pid << ActiveRecord::Base.connection.select_value("SELECT pg_backend_pid()")
          results << [ :second, second_scope.call { second.call } ]
        rescue StandardError => e
          results << [ :second, e ]
        end
      end
      wait_for_database_lock!(Timeout.timeout(30) { second_pid.pop })
    ensure
      resume << true
      [ holder, waiter ].compact.each { |thread| Timeout.timeout(30) { thread.join } }
    end
    2.times.map { results.pop }.to_h
  end

  # Holds the company row lock on another connection, starts the work, and
  # proves it waits there while the check row is still free.
  def expect_waits_on_company_lock(check_id, model)
    locked = Queue.new
    release = Queue.new
    worker_pid = Queue.new
    results = Queue.new
    holder = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        TenantScope.as_system(reason: "Hold the company lock in a concurrency spec") do
          ActiveRecord::Base.transaction do
            Company.lock.find(company.id)
            locked << true
            release.pop
          end
        end
      end
    end
    worker = nil
    begin
      Timeout.timeout(30) { locked.pop }
      worker = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          worker_pid << ActiveRecord::Base.connection.select_value("SELECT pg_backend_pid()")
          results << TenantScope.with_company(company.id) { yield }
        rescue StandardError => e
          results << e
        end
      end
      wait_for_database_lock!(Timeout.timeout(30) { worker_pid.pop })
      check_free = TenantScope.with_company(company.id) do
        model.transaction { model.where(id: check_id).lock("FOR UPDATE NOWAIT").to_a.size == 1 }
      end
      expect(check_free).to be(true)
    ensure
      release << true
      [ holder, worker ].compact.each { |thread| Timeout.timeout(30) { thread.join } }
    end
    expect(results.pop).to eq(1)
  end

  def deliveries_per_item
    items.map { |item| CheckEvent.where(payroll_item_id: item.id, event_type: "delivered").count }
  end

  it "makes a single record wait for an overlapping batch, then report the check already issued" do
    first, second, = items
    outcome = overlap(
      first: -> { batch(first, second) },
      hold_item: second,
      second: -> { PayrollItem.find(second.id).mark_delivered!(expected_fingerprint: PayrollItem.find(second.id).issue_fingerprint, user: User.find(admin.id), expected_check_number: "5001", expected_net_pay: "500", **handoff) }
    )

    expect(outcome[:first].recorded.map(&:id)).to eq([ first.id, second.id ])
    expect(outcome[:second]).to include(already_delivered: true)
    expect(deliveries_per_item).to eq([ 1, 1, 0 ])
  end

  it "makes an overlapping batch wait, then record only the checks the first batch didn't" do
    first, second, third = items
    outcome = overlap(
      first: -> { batch(first, second) },
      hold_item: second,
      second: -> { batch(second, third) }
    )

    expect(outcome[:first].recorded.size).to eq(2)
    expect(outcome[:second].recorded.map(&:id)).to eq([ third.id ])
    expect(outcome[:second].already_delivered_count).to eq(1)
    expect(deliveries_per_item).to eq([ 1, 1, 1 ])
  end

  def wait_for_database_lock!(backend_pid)
    pid = Integer(backend_pid)
    Timeout.timeout(30) do
      loop do
        state = ActiveRecord::Base.connection.select_value("SELECT wait_event_type FROM pg_stat_activity WHERE pid = #{pid}")
        break if state == "Lock"

        sleep 0.01
      end
    end
  end

  # Removes only this example's rows. The append-only guards are user
  # triggers, switched off on just these tables for the cleanup's own
  # transaction (no replication privilege needed); foreign keys stay on, so
  # rows go children first: a delete a child row still blocks is retried on
  # the next pass.
  def cleanup!
    connection = ActiveRecord::Base.connection
    columns = connection.select_rows(<<~SQL).group_by(&:last).transform_values { |rows| rows.map(&:first) }
      SELECT table_name, column_name FROM information_schema.columns
      WHERE table_schema = current_schema() AND table_name NOT LIKE 'pg_%'
        AND column_name IN ('company_id', 'payroll_item_id', 'employee_id', 'organization_id', 'user_id')
        AND table_name IN (SELECT table_name FROM information_schema.tables WHERE table_schema = current_schema() AND table_type = 'BASE TABLE')
    SQL
    organization_ids = [ organization.id, *@moved_to_organization_ids ].compact.uniq
    company_ids = [ company.id ]
    ids = {
      "company_id" => company_ids,
      "payroll_item_id" => connection.select_values("SELECT id FROM payroll_items WHERE company_id IN (#{company_ids.join(',')})"),
      "employee_id" => connection.select_values("SELECT id FROM employees WHERE company_id IN (#{company_ids.join(',')})"),
      "user_id" => User.unscoped.where(organization_id: organization_ids).or(User.unscoped.where(company_id: company_ids)).pluck(:id),
      "organization_id" => organization_ids
    }
    deletes = ids.flat_map do |column, values|
      next [] if values.empty?

      Array(columns[column]).map { |table| [ table, "#{column} IN (#{values.join(',')})" ] }
    end
    deletes += [ [ "users", "id IN (#{ids['user_id'].presence&.join(',') || 'NULL'})" ],
                 [ "companies", "id IN (#{company_ids.join(',')})" ], [ "organizations", "id IN (#{organization_ids.join(',')})" ] ]
    tables = deletes.map(&:first).uniq
    TenantScope.as_system(reason: "Clean delivery concurrency fixtures") do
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
