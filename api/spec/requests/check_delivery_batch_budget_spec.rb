# frozen_string_literal: true

require "rails_helper"

# "Record issued" for many prepared checks takes the company lock, which every
# check writer of the company waits on, so the work under it is bounded: a
# full batch renders its checks first and holds the lock only to record them.
RSpec.describe "Recording prepared checks as issued: query budget", type: :request do
  before { ensure_verified_test_tax_years(2026) }

  let!(:company) { create(:company, next_check_number: 3000, check_stock_type: "bottom_check") }
  let!(:admin_user) { User.create!(company: company, email: "budget-admin@example.com", name: "Budget Admin", role: "admin", active: true) }
  let!(:pay_period) do
    create(:pay_period, :committed, company: company,
      start_date: Date.new(2026, 3, 1), end_date: Date.new(2026, 3, 14), pay_date: Date.new(2026, 3, 19))
  end
  let(:printer_profile) do
    PrinterProfile.create!(organization: company.organization, name: "Budget Printer", check_stock_type: "bottom_check",
      check_offset_x: 0, check_offset_y: 0)
  end
  let(:stored) { {} }
  let(:storage) do
    instance_double(R2StorageService).tap do |service|
      allow(service).to receive(:upload) { |key, io, **| stored[key] = io.read }
      allow(service).to receive(:download) { |key| stored[key] }
      allow(service).to receive(:delete) { |key| stored.delete(key) }
    end
  end

  def prepared_checks(size, first_number)
    items = size.times.map do |index|
      create(:payroll_item, :with_check, pay_period: pay_period, employee: create(:employee, company: company),
        check_number: (first_number + index).to_s, net_pay: 500, gross_pay: 600, total_deductions: 100)
    end
    CheckPrintRunGenerationService.new(pay_period: pay_period, actor: admin_user, payroll_item_ids: items.map(&:id),
      non_employee_check_ids: [], starting_slot: 1, printer_profile_id: printer_profile.id,
      printer_profile_lock_version: printer_profile.lock_version, storage: storage).call
    items.map do |item|
      { payroll_item_id: item.id, check_number: item.check_number, net_pay: item.net_pay.to_s, fingerprint: item.reload.issue_fingerprint }
    end
  end

  # Records the checks issued in one request. Counts every query, and the
  # queries, stub-rendering queries and seconds while the batch holds the
  # company lock (from CheckWriteLock until its transaction ends).
  def record_batch(checks)
    held = false
    held_since = nil
    stats = { queries: 0, locked_queries: 0, locked_render_queries: 0, locked_seconds: 0.0 }
    allow(CheckWriteLock).to receive(:lock!).and_wrap_original do |original, **kwargs|
      original.call(**kwargs).tap do
        unless held
          held = true
          held_since = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          release = lambda do
            stats[:locked_seconds] += Process.clock_gettime(Process::CLOCK_MONOTONIC) - held_since
            held = false
          end
          transaction = ApplicationRecord.connection.current_transaction
          transaction.after_commit(&release)
          transaction.after_rollback(&release)
        end
      end
    end
    counter = lambda do |*, payload|
      next if payload[:name] == "SCHEMA" || payload[:cached]

      stats[:queries] += 1
      next unless held

      stats[:locked_queries] += 1
      stats[:locked_render_queries] += 1 if payload[:sql].match?(RENDER_QUERY)
    end
    ActiveSupport::Notifications.subscribed(counter, "sql.active_record") do
      post "/api/v1/admin/pay_periods/#{pay_period.id}/checks/mark_all_delivered",
        params: { checks: checks, delivered_on: "2026-03-19", delivery_method: "hand_delivery", attestation: true }
    end
    stats
  end

  # Queries rendering one check stub makes (its year-to-date lines), not the
  # review's company-wide watermark.
  RENDER_QUERY = /\ASELECT "historical_employee_ytd_balances"\.\*|\ASELECT 1 AS one FROM "payroll_bridge_overlap_decisions"/

  it "renders a full batch of #{CheckDeliveryBatch::MAX_CHECKS} checks before the company lock and holds it only to record them" do
    size = CheckDeliveryBatch::MAX_CHECKS
    stats = record_batch(prepared_checks(size, 3100))

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("meta", "recorded_count")).to eq(size)
    expect(CheckEvent.where(event_type: "delivered", payroll_item_id: PayrollItem.where(pay_period: pay_period).select(:id)).count).to eq(size)
    # Measured at 100 checks: 1,103 queries under the lock while the checks
    # were rendered there; now 824, 8 per check (its row lock, the cutover
    # fence read of LegacyContinuityGuard, its delivered event with that
    # event's own guards, its activity entry) and 24 fixed.
    expect(stats[:locked_render_queries]).to eq(0)
    expect(stats[:locked_queries]).to be <= 30 + (size * 8)
    puts format("\n  %d checks: %d queries, %d under the company lock for %.2fs",
      size, stats[:queries], stats[:locked_queries], stats[:locked_seconds]) if ENV["BUDGET_REPORT"]
  end

  # The example itself changes a check between rendering and the lock.
  it "renders again under the lock any check whose inputs changed after it was rendered, and refuses it", check_write_guard: false do
    checks = prepared_checks(3, 3300)
    changed = PayrollItem.find(checks.second[:payroll_item_id])
    allow_any_instance_of(CheckIssueReview).to receive(:render_all).and_wrap_original do |original|
      # Only the rendered memo changes; number, amount, payee and address stay.
      original.call.tap { changed.update_columns(check_memo: "Changed after review") }
    end

    stats = record_batch(checks)

    expect(response.parsed_body).to include("code" => "check_changed")
    expect(stats[:locked_render_queries]).to be_positive
    expect(CheckEvent.where(event_type: "delivered", payroll_item_id: checks.map { |check| check[:payroll_item_id] })).to be_empty
  end
end
