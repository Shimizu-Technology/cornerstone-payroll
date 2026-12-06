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
    [
      Api::V1::Admin::PayrollItemsController, Api::V1::Admin::TimecardImportsController,
      Api::V1::Admin::TimecardsController, Api::V1::Admin::TimeTrackingImportsController
    ].each do |controller|
      allow_any_instance_of(controller).to receive(:current_company_id).and_return(company.id)
      allow_any_instance_of(controller).to receive(:current_user).and_return(actor)
      allow_any_instance_of(controller).to receive(:current_user_id).and_return(actor.id)
    end
  end

  after do
    Timecard.where(company: company).destroy_all
    TimeTrackingSource.where(company: company).destroy_all
    item_ids = PayrollItem.where(company: company).select(:id)
    PayrollItemEarning.where(payroll_item_id: item_ids).delete_all
    PayrollItemDeduction.where(payroll_item_id: item_ids).delete_all
    PayrollItem.where(company: company).delete_all
    EmployeeCompensationChange.where(company: company).delete_all
    with_audit_log_owner_escape_hatch { AuditLog.where(company: company).delete_all }
    period.delete
    CompanyWorkweek.where(company: company).delete_all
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

  it "calculates a new OCR timecard row at the concurrently updated rate" do
    timecard = Timecard.create!(company: company, pay_period: period, employee_name: employee.full_name,
      ocr_status: "reviewed", reviewed_by_name: "Admin", reviewed_at: Time.current,
      period_start: period.start_date, period_end: period.end_date)
    timecard.punch_entries.create!(card_day: 1, date: period.start_date, clock_in: "08:00", clock_out: "16:00",
      confidence: 0.95, review_state: "approved", reviewed_by_name: "Admin")

    post_during_rate_change("/api/v1/admin/timecards/#{timecard.id}/apply_to_payroll",
      pay_period_id: period.id, employee_id: employee.id)

    expect(timecard.reload.applied_payroll_item).to have_attributes(pay_rate: 17, hours_worked: 8, gross_pay: 136)
  end

  it "uses the concurrently updated rate for a new connected time import row" do
    workweek = CompanyWorkweek.create!(company: company, starts_on_weekday: 0, starts_at_minutes: 0,
      timezone: "Pacific/Guam", source: "operator_confirmed", confirmation_status: "confirmed",
      confirmed_by: actor, confirmed_at: Time.current, effective_on: period.start_date, notes: "Synthetic workweek")
    period.update!(company_workweek: workweek)
    source = create(:time_tracking_source, company: company)
    import = source.time_tracking_imports.create!(pay_period: period, start_date: period.start_date, end_date: period.end_date,
      fetch_start_date: period.start_date, fetch_end_date: period.end_date, source_payload_hash: Digest::SHA256.hexdigest("synthetic"),
      processed_payload: {
        schema_version: TimeTracking::PayloadValidator::CONTRACT_VERSION, validation_version: "time_summary_v1",
        start_date: period.start_date.iso8601, end_date: period.end_date.iso8601,
        legal_workweek: { company_workweek_id: workweek.id, starts_on_weekday: 0, starts_at_minutes: 0, timezone: "Pacific/Guam" },
        rows: [ { source_user_id: "synthetic", employee_id: employee.id, regular_hours: 8, overtime_hours: 0 } ]
      })

    post_during_rate_change("/api/v1/admin/pay_periods/#{period.id}/apply_time_tracking_import", import_id: import.id)

    expect(import.reload.status).to eq("applied")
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
