# frozen_string_literal: true

require "rails_helper"
require "timeout"

RSpec.describe "Payroll writes concurrent with a pay-rate change", :postgres_concurrency, type: :request do
  self.use_transactional_tests = false

  let!(:tax_tables) { ensure_verified_test_tax_years(2026) }
  let!(:company) { create(:company) }
  let!(:actor) { create(:user, company: company, role: "admin") }
  let!(:department) { create(:department, company: company) }
  let!(:employee) { create(:employee, company: company, department: department, pay_rate: 15) }
  let!(:period) do
    create(:pay_period, company: company, start_date: Date.new(2026, 11, 16),
      end_date: Date.new(2026, 11, 29), pay_date: Date.new(2026, 12, 3))
  end

  before do
    [ Api::V1::Admin::PayrollItemsController, Api::V1::Admin::TimecardImportsController ].each do |controller|
      allow_any_instance_of(controller).to receive(:current_company_id).and_return(company.id)
      allow_any_instance_of(controller).to receive(:current_user).and_return(actor)
      allow_any_instance_of(controller).to receive(:current_user_id).and_return(actor.id)
    end
  end

  after do
    item_ids = PayrollItem.where(company: company).select(:id)
    PayrollItemEarning.where(payroll_item_id: item_ids).delete_all
    PayrollItemDeduction.where(payroll_item_id: item_ids).delete_all
    PayrollItem.where(company: company).delete_all
    EmployeeCompensationChange.where(company: company).delete_all
    AuditLog.where(company: company).delete_all
    period.delete
    employee.delete
    department.delete
    actor.delete
    company.delete
    company.organization.delete
    tax_tables.each(&:destroy!)
  end

  it "does not save the old calculation over a concurrently written recalculation marker" do
    item = create(:payroll_item, company: company, pay_period: period, employee: employee, hours_worked: 8)

    post_during_rate_change("/api/v1/admin/pay_periods/#{period.id}/payroll_items/#{item.id}/recalculate") do
      expect(PayrollCompensationImpact.recalculation_required?(item.reload)).to be(true)
    end

    item.reload
    expect([ item.pay_rate, PayrollCompensationImpact.recalculation_required?(item) ]).to eq([ 17, false ])
    expect(item.gross_pay).to eq(136)
  end

  it "uses the new rate when importing a row that did not exist when the rate changed" do
    post_during_rate_change("/api/v1/admin/pay_periods/#{period.id}/apply_timecard_import",
      pay_period_id: period.id, mappings: [ { employee_id: employee.id, regular_hours: 8 } ])

    expect(period.payroll_items.sole).to have_attributes(pay_rate: 17, hours_worked: 8)
  end

  def post_during_rate_change(path, params = {})
    request_pid = Queue.new
    before_save = Queue.new
    release_save = Queue.new
    allow_any_instance_of(PayrollItem).to receive(:save!).and_wrap_original do |save, *args, **kwargs, &block|
      if Thread.current[:pause_payroll_save]
        Thread.current[:pause_payroll_save] = false
        before_save << true
        Timeout.timeout(10) { release_save.pop }
      end
      save.call(*args, **kwargs, &block)
    end

    request_thread = nil
    ApplicationRecord.transaction do
      Company.lock.find(company.id)
      writer_pid = ApplicationRecord.connection.raw_connection.backend_pid
      request_thread = Thread.new do
        ApplicationRecord.connection_pool.with_connection do |connection|
          request_pid << connection.raw_connection.backend_pid
          Thread.current[:pause_payroll_save] = true
          session = ActionDispatch::Integration::Session.new(Rails.application)
          session.post(path, params: params, as: :json)
          session.response
        end
      end

      payroll_pid = Timeout.timeout(10) { request_pid.pop }
      # With the fix the request waits for the company lock before reading pay.
      # Without it, let the request reach save with the old compensation, then
      # commit the rate write before allowing the stale payroll save to proceed.
      Timeout.timeout(10) do
        until !before_save.empty? || !request_thread.alive? || ApplicationRecord.connection.select_value(
          "SELECT #{Integer(writer_pid)} = ANY(pg_blocking_pids(#{Integer(payroll_pid)}))"
        )
          sleep 0.01
        end
      end
      EmployeeCompensationChangeService.new(employee: employee, actor: actor, source: "staff",
        effective_on: period.start_date, pay_rate: 17, reason: "Synthetic rate change").call!
      yield if block_given?
    end
    release_save << true

    result = Timeout.timeout(10) { request_thread.value }
    expect(result).to have_http_status(:ok), result.body
  ensure
    release_save << true
    request_thread&.join(10)
  end
end
