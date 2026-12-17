# frozen_string_literal: true

require 'rails_helper'
require "timeout"

RSpec.describe TimeTracking::ExactLineCorrectionService, :check_write_guard do
  include_context "exact source correction fixtures"

  it 'commits once, preserves original and frozen proof, and reports accounting coverage separately from paid' do
    frozen_original = original_item.attributes
    frozen_batch = next_import.raw_payload.deep_dup
    preview = service.preview
    expect(preview[:deltas][:gross_pay]).to eq(-25.0)
    disposition = confirm(preview)
    item = disposition.corrective_payroll_item
    expect(item.gross_pay).to eq(-25)
    expect(item.check_number).to be_nil
    expect(item.pay_period).to be_committed
    expect(confirm(preview).id).to eq(disposition.id)
    expect(PayrollItem.where(correction_for_payroll_item_id: original_item.id).count).to eq(1)
    expect(original_item.reload.attributes).to eq(frozen_original)
    expect(next_import.reload.raw_payload).to eq(frozen_batch)
    payload = disposition.time_tracking_correction_receipt.payload
    expect(payload['external_pay_period_id']).to eq(item.pay_period_id.to_s)
    expect(payload['metadata']).to include('accounting_only' => true)
    expect(payload.keys.grep(/payment/)).to be_empty
    expect(TimeTracking::CorrectionCoverage.new(next_import).ordinary_employees).to be_empty
    expect(TimeTracking::CorrectionCoverage.new(next_import).verify_complete!).to eq(true)
    summary = TimeTracking::AllocationStatusSummary.call(next_import)
    expect(summary[:line_count]).to eq(1)
    expect(summary[:accounting_corrections][:total_hours]).to eq(-1)
    expect(summary[:paid][:line_count]).to eq(0)
  end

  it "keeps an existing exact correction digest after a rollback review flag is set" do
    preview = service.preview
    original_period.update_columns(rollback_review_required: true)
    expect(service.preview.fetch(:proof_digest)).to eq(preview.fetch(:proof_digest))
    expect(confirm(preview)).to be_persisted
  end

  it "confirms an existing proof after newer compensation activates" do
    activation = PayrollBusinessClock.today + 2
    change_compensation!(employee, effective_on: activation, pay_rate: 31)
    change_wage_rate!(rate, effective_on: activation, rate: 31)
    preview = service.preview
    SyncEffectiveCompensationJob.perform_now(as_of: activation)
    expect(rate.reload.rate).to eq(31)
    disposition = confirm(preview)
    expect(disposition.corrective_payroll_item.gross_pay).to eq(-25)
  end

  it 'preserves ordinary negative guards until explicit accounting disposition' do
    result = TimeTracking::ApplyImportService.new(import: next_import, mappings: [], applied_by: actor,
      acknowledge_negative_adjustments: true, negative_adjustment_note: 'Reviewed exact correction').call
    expect(result[:errors]).not_to be_empty
    expect(next_import.reload.status).to eq('previewed')
    confirm
    result = TimeTracking::ApplyImportService.new(import: next_import, mappings: [], applied_by: actor).call
    expect(result[:errors]).to eq([])
    expect(next_import.reload.status).to eq('applied')
    expect(next_period.payroll_items.count).to eq(0)
  end

  %w[unissued prepared voided_payment direct_deposit_unconfirmed].each do |payment_state|
    context "an original #{payment_state} payment" do
      let(:original_payment_state) { payment_state }

      it "rejects negative accounting before money changes because original payment is unverified" do
        original = original_item.attributes
        expect { service.preview }.to raise_error(ArgumentError, /Original payment not verified/)
        expect(PayrollItem.where(correction_for_payroll_item_id: original_item.id)).not_to exist
        expect(TimeTrackingCorrectionDisposition.count).to eq(0)
        expect(original_item.reload.attributes).to eq(original)
      end
    end
  end

  context "a bank-confirmed original direct deposit" do
    let(:original_payment_state) { "direct_deposit_confirmed" }

    it "permits the accounting-only negative adjustment without creating a cash instrument" do
      disposition = confirm
      expect(disposition.corrective_payroll_item.gross_pay).to eq(-25)
      expect(disposition.corrective_payroll_item.check_number).to be_nil
      expect(original_item.reload.direct_deposit_payment_confirmation.bank_reference).to eq("SYNTHETIC-BANK-CONFIRMED")
      expect(disposition.time_tracking_correction_receipt.payload.keys.grep(/payment/)).to be_empty
    end
  end

  it "rejects zero-net original records instead of inventing a cash payment basis" do
    original_item.update_columns(net_pay: 0)
    expect { service.preview }.to raise_error(ArgumentError, /Original payment not verified/)
    expect(TimeTrackingCorrectionDisposition.count).to eq(0)
  end

  it "rejects replaced instrument history even if an older delivery event remains" do
    original_item.check_events.create!(user: actor, event_type: "replaced", check_number: original_item.check_number)
    expect { service.preview }.to raise_error(ArgumentError, /Original payment not verified/)
    expect(TimeTrackingCorrectionDisposition.count).to eq(0)
  end

  it "rejects an original payment evidence head that changed after preview" do
    preview = service.preview
    original_item.check_reconciliation_events.create!(company: company, pay_period: original_period, recorded_by: actor,
      event_type: "cleared", check_number: original_item.check_number, amount: original_item.net_pay,
      effective_on: database_guam_today, evidence_type: "bank_statement",
      evidence_reference: "Synthetic clearing evidence", idempotency_key: SecureRandom.uuid)
    expect { confirm(preview) }.to raise_error(ArgumentError, /history changed/)
    expect(TimeTrackingCorrectionDisposition.count).to eq(0)
  end

  context "a paycheck with several verified daily allocations" do
    let(:original_regular_hours) { 10 }
    let(:original_import) do
      make_import(original_period, 4, "current", "ORIGINAL", status: "applied", daily_lines: [
        { source_time_entry_id: "101", total_hours: 4, regular_hours: 4, overtime_hours: 0 },
        { source_time_entry_id: "102", line_key: "7:2500:day2", original_work_date: "2026-10-06", total_hours: 6, regular_hours: 6, overtime_hours: 0 }
      ])
    end

    it "corrects the target day against whole-paycheck totals and preserves every original daily line and other payroll item" do
      other_employee = create(:employee, company: company)
      other_item = create(:payroll_item, company: company, employee: other_employee, pay_period: original_period)
      frozen_original = original_item.attributes
      frozen_other = other_item.attributes
      frozen_allocations = original_item.time_tracking_entry_allocations.order(:id).map(&:attributes)
      frozen_batch = original_import.raw_payload.deep_dup
      preview = service.preview
      expect(preview[:original][:gross_pay]).to eq(250)
      expect(preview[:corrected][:gross_pay]).to eq(225)
      disposition = confirm(preview)
      expect(disposition.original_allocation_id).to eq(allocation.id)
      expect(disposition.corrective_payroll_item.hours_worked).to eq(-1)
      expect(disposition.corrective_payroll_item.gross_pay).to eq(-25)
      expect(original_item.reload.attributes).to eq(frozen_original)
      expect(other_item.reload.attributes).to eq(frozen_other)
      expect(original_item.time_tracking_entry_allocations.order(:id).map(&:attributes)).to eq(frozen_allocations)
      expect(original_import.reload.raw_payload).to eq(frozen_batch)
      expect(TimeTracking::CorrectionCoverage.new(next_import).verify_complete!).to eq(true)
    end

    context "overtime on several days" do
      let(:original_regular_hours) { 16 }
      let(:original_overtime_hours) { 3 }
      let(:original_import) do
        make_import(original_period, 10, "current", "ORIGINAL", status: "applied", daily_lines: [
          { source_time_entry_id: "101", total_hours: 10, regular_hours: 8, overtime_hours: 2 },
          { source_time_entry_id: "102", line_key: "7:2500:day2", original_work_date: "2026-10-06", total_hours: 9, regular_hours: 8, overtime_hours: 1 }
        ])
      end
      let(:next_import) do
        make_import(next_period, -1, "correction", "NEXT", daily_lines: [
          { source_time_entry_id: "101", total_hours: -1, regular_hours: 0, overtime_hours: -1 }
        ])
      end

      it "reduces only the target day's overtime using the historical whole-item overtime total" do
        preview = service.preview
        expect(preview[:original][:gross_pay]).to eq(512.5)
        expect(preview[:corrected][:gross_pay]).to eq(475)
        disposition = confirm(preview)
        expect(disposition.corrective_payroll_item.hours_worked).to eq(0)
        expect(disposition.corrective_payroll_item.overtime_hours).to eq(-1)
        expect(disposition.corrective_payroll_item.gross_pay).to eq(-37.5)
        expect(original_item.reload.overtime_hours).to eq(3)
        expect(original_item.time_tracking_entry_allocations.sum(:overtime_hours)).to eq(3)
      end

      it "rejects a delta that consumes overtime allocated to another day" do
        next_import.update_columns(raw_payload: next_import.raw_payload)
        changed = next_import.raw_payload.deep_dup
        entry = changed["employees"].first["adjustments"].first
        entry["total_hours"] = entry["overtime_hours"] = -3
        changed["employees"].first["total_hours"] = changed["employees"].first["overtime_hours"] = -3
        changed["summary"]["total_hours"] = changed["summary"]["overtime_hours"] = -3
        changed["export"]["checksum"] = TimeTracking::CanonicalPayload.checksum(changed.except("export"))
        next_import.update_columns(raw_payload: changed, source_payload_hash: changed["export"]["checksum"], external_batch_checksum: changed["export"]["checksum"])
        expect { service.preview }.to raise_error(ArgumentError, /original.*line.*hours/)
      end
    end

    it "accepts a display-name-only category rename with unchanged stable earning identity" do
      replacement = make_import(next_period, -1, "correction", "RENAMED", category_name: "Flight time renamed")
      allow_any_instance_of(TimeTracking::Client).to receive(:payroll_batch).and_return(replacement.raw_payload)
      renamed_service = described_class.new(import: replacement, actor: actor, source_user_id: "42", source_time_entry_id: "101", line_key: "7:2500")
      preview = renamed_service.preview
      expect(preview[:deltas][:gross_pay]).to eq(-25)
      result = renamed_service.confirm!(preview_token: preview[:preview_token], reason: "Verified renamed category identity", acknowledge_accounting_only: true)
      expect(result.corrective_payroll_item.gross_pay).to eq(-25)
      expect(original_item.time_tracking_entry_allocations.count).to eq(2)
    end

    context "one persisted historical earning row" do
      let(:original_wage_rate_hours) do
        [ { "employee_wage_rate_id" => rate.id, "rate" => 25, "regular_hours" => 10, "overtime_hours" => 0,
          "holiday_hours" => 0, "pto_hours" => 0, "label" => "Flight Hours", "active" => true, "is_primary" => true } ]
      end

      it "preserves the single-rate earning proof while correcting one day" do
        original = original_item.attributes
        preview = service.preview
        expect(preview[:original][:gross_pay]).to eq(250)
        expect(preview[:corrected][:gross_pay]).to eq(225)
        disposition = confirm(preview)
        expect(disposition.corrective_payroll_item.gross_pay).to eq(-25)
        expect(original_item.reload.attributes).to eq(original)
      end
    end

    context "mixed original source earning identities" do
      let(:original_import) do
        make_import(original_period, 4, "current", "ORIGINAL", status: "applied", daily_lines: [
          { source_time_entry_id: "101", total_hours: 4, regular_hours: 4, overtime_hours: 0 },
          { source_time_entry_id: "102", line_key: "other-category", original_work_date: "2026-10-06", total_hours: 6,
            regular_hours: 6, overtime_hours: 0, source_category_id: "8", category: { id: 8, key: "other_earning", name: "Other" } }
        ])
      end

      it "rejects a paycheck whose original daily union spans earning categories" do
        expect { service.preview }.to raise_error(ArgumentError, /one earning\/rate/)
        expect(TimeTrackingCorrectionDisposition.count).to eq(0)
      end
    end

    it "rejects a foreign user identity injected into another original daily allocation" do
      second = original_item.time_tracking_entry_allocations.where.not(id: allocation.id).first
      ApplicationRecord.connection.execute("UPDATE time_tracking_entry_allocations SET source_user_uuid = '#{SecureRandom.uuid}' WHERE id = #{Integer(second.id)}")
      expect { service.preview }.to raise_error(ArgumentError, /Original allocation coverage/)
      expect(TimeTrackingCorrectionDisposition.count).to eq(0)
    end

    it "rejects original daily sums that no longer equal the posted paycheck inputs" do
      original_item.update_columns(hours_worked: 11)
      expect { service.preview }.to raise_error(ArgumentError, /sum to the original paycheck/)
      expect(TimeTrackingCorrectionDisposition.count).to eq(0)
    end

    it "rejects incomplete original allocation coverage" do
      second = original_item.time_tracking_entry_allocations.where.not(id: allocation.id).first
      ApplicationRecord.connection.execute("DELETE FROM time_tracking_entry_allocations WHERE id = #{Integer(second.id)}")
      expect { service.preview }.to raise_error(ArgumentError, /original.*allocation.*coverage|original.*allocation.*union/i)
      expect(TimeTrackingCorrectionDisposition.count).to eq(0)
    end

    it "binds every original allocation in the reviewed digest" do
      preview = service.preview
      second = original_item.time_tracking_entry_allocations.where.not(id: allocation.id).first
      ApplicationRecord.connection.execute("UPDATE time_tracking_entry_allocations SET updated_at = updated_at + interval '1 second' WHERE id = #{Integer(second.id)}")
      expect { confirm(preview) }.to raise_error(ArgumentError, /history changed/)
      expect(TimeTrackingCorrectionDisposition.count).to eq(0)
    end
  end

  context "concurrent exact-line confirmations", :postgres_concurrency do
    self.use_transactional_tests = false

    # This example commits fixtures so separate PostgreSQL connections can see
    # them. Capture IDs before setup and remove only that fixture delta after
    # joining all owned workers, including append-only audit and ledger rows.
    around do |example|
      connection = ApplicationRecord.connection
      raise "Concurrency fixtures require the test environment" unless Rails.env.test?
      tables = connection.tables.filter_map do |table|
        key = connection.primary_key(table)
        next unless key.is_a?(String) && !table.in?(%w[schema_migrations ar_internal_metadata])
        [ table, key, connection.select_values("SELECT #{connection.quote_column_name(key)} FROM #{connection.quote_table_name(table)}").to_set ]
      end
      example.run
    ensure
      connection.disable_referential_integrity do
        tables.each do |table, key, existing|
          current = connection.select_values("SELECT #{connection.quote_column_name(key)} FROM #{connection.quote_table_name(table)}")
          created = current.reject { |id| existing.include?(id) }
          next if created.empty?
          connection.execute("DELETE FROM #{connection.quote_table_name(table)} WHERE #{connection.quote_column_name(key)} IN (#{created.map { |id| connection.quote(id) }.join(',')})")
        end
      end
    end

    it "queues a failed receipt only once when two operators retry concurrently" do
      receipt = confirm.time_tracking_correction_receipt
      receipt.update!(last_error: "Exact source response was not verified", enqueued_at: Time.current)
      payload = receipt.payload.deep_dup
      event_id = receipt.event_id
      outcomes = Queue.new
      expect(TimeTrackingCorrectionReceiptJob).to receive(:perform_later).with(receipt.id).once
      workers = 2.times.map do
        Thread.new do
          ApplicationRecord.connection_pool.with_connection do
            outcomes << TimeTrackingCorrectionReceipt.find(receipt.id).dispatch!(retry_failed: true)
          end
        end
      end
      workers.each { |thread| Timeout.timeout(20) { thread.join } }
      expect(2.times.map { outcomes.pop }.sort_by(&:to_s)).to eq([ false, true ])
      expect(receipt.reload.delivery_snapshot[:status]).to eq("pending")
      expect(receipt.payload).to eq(payload)
      expect(receipt.event_id).to eq(event_id)
      expect(PayrollItem.where(correction_for_payroll_item_id: original_item.id).count).to eq(1)
    ensure
      workers&.each { |thread| Timeout.timeout(20) { thread.join } }
    end

    it "serializes receipt delivery workers and never posts accounting money or source event twice" do
      receipt = confirm.time_tracking_correction_receipt
      payload = receipt.payload.deep_dup
      initial_counts = [ PayPeriod.count, PayrollItem.count, TimeTrackingCorrectionDisposition.count, TimeTrackingCorrectionReceipt.count ]
      entered = Queue.new
      release = Queue.new
      outcomes = Queue.new
      calls = 0
      mutex = Mutex.new
      allow_any_instance_of(TimeTracking::Client).to receive(:record_accounting_correction_event).with(**payload.deep_symbolize_keys) do
        mutex.synchronize { calls += 1 }
        entered << true
        release.pop
        {}
      end
      first = Thread.new do
        ApplicationRecord.connection_pool.with_connection do
          TimeTrackingCorrectionReceiptJob.new.perform(receipt.id)
          outcomes << :confirmed
        end
      end
      entered.pop(timeout: 10) || raise(Timeout::Error, "Delivery worker did not start")
      second = Thread.new do
        ApplicationRecord.connection_pool.with_connection do
          TimeTrackingCorrectionReceiptJob.new.perform(receipt.id)
          outcomes << :confirmed
        end
      end
      release << true
      [ first, second ].each { |thread| Timeout.timeout(20) { thread.join } }
      expect(2.times.map { outcomes.pop }).to eq([ :confirmed, :confirmed ])
      expect(calls).to eq(1)
      expect(receipt.reload.delivery_snapshot[:status]).to eq("confirmed")
      expect(receipt.last_error).to be_nil
      expect(receipt.payload).to eq(payload)
      expect([ PayPeriod.count, PayrollItem.count, TimeTrackingCorrectionDisposition.count, TimeTrackingCorrectionReceipt.count ]).to eq(initial_counts)
    ensure
      release&.push(true)
      [ first, second ].compact.each { |thread| Timeout.timeout(20) { thread.join } }
    end

    it "returns the same corrective item, disposition and outbox when two confirmations race" do
      preview = service.preview
      ready = Queue.new
      release = Queue.new
      outcomes = Queue.new
      workers = 2.times.map do
        Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            ready << true
            release.pop
            worker = described_class.new(import: TimeTrackingImport.find(next_import.id), actor: User.find(actor.id),
              source_user_id: "42", source_time_entry_id: "101", line_key: "7:2500")
            row = worker.confirm!(preview_token: preview[:preview_token], reason: "Verified concurrent source correction", acknowledge_accounting_only: true)
            outcomes << row.id
          rescue StandardError => error
            outcomes << error
          end
        end
      end
      2.times { ready.pop(timeout: 10) || raise(Timeout::Error, "Worker did not start") }
      2.times { release << true }
      workers.each { |thread| Timeout.timeout(20) { thread.join } }
      results = 2.times.map { outcomes.pop }
      expect(results).to all(be_a(Integer))
      expect(results.uniq.length).to eq(1)
      expect(PayrollItem.where(correction_for_payroll_item_id: original_item.id).count).to eq(1)
      expect(TimeTrackingCorrectionDisposition.where(time_tracking_import: next_import).count).to eq(1)
      expect(TimeTrackingCorrectionReceipt.where(time_tracking_correction_disposition_id: results.first).count).to eq(1)
      expect(original_item.reload.hours_worked).to eq(4)
    ensure
      workers&.each { |thread| Timeout.timeout(20) { thread.join } }
    end
  end

  context "source version proof" do
    let(:next_import) { make_import(next_period, -1, "correction", "NEXT", entry_version: 0) }

    it "rejects a frozen correction version that does not advance the original" do
      expect { service.preview }.to raise_error(ArgumentError, /version.*does not advance/)
      expect(TimeTrackingCorrectionDisposition.count).to eq(0)
    end
  end

  context "mixed batch" do
    let(:next_import) { make_import(next_period, -1, "correction", "NEXT", mixed: true) }

    it "accounts for all three frozen lines through disjoint correction and ordinary same-run allocations" do
      confirm
      expect(TimeTracking::CorrectionCoverage.new(next_import).processed_payload["rows"].size).to eq(2)
      result = TimeTracking::ApplyImportService.new(import: next_import, mappings: [], applied_by: actor).call
      expect(result[:errors]).to eq([])
      expect(result[:applied].size).to eq(2)
      expect(next_import.time_tracking_entry_allocations.count).to eq(2)
      expect(next_import.time_tracking_entry_allocations.sum(:regular_hours)).to eq(8)
      expect(TimeTracking::CorrectionCoverage.new(next_import).verify_complete!).to eq(true)
      expect(next_period.payroll_items.pluck(:hours_worked)).to eq([ 4, 4 ])
      expect(original_item.reload.hours_worked).to eq(4)
      expect(TimeTracking::AllocationStatusSummary.call(next_import)[:total_hours]).to eq(7)
      expect(TimeTracking::AllocationStatusSummary.call(next_import)[:paid][:line_count]).to eq(0)
      links = PayPeriodTimeTrackingSummary.call(next_period)[:linked_source_records].first[:correction_dispositions]
      expect(links.first).to include(original_pay_period_id: original_period.id, original_payroll_item_id: original_item.id,
        corrective_pay_period_id: TimeTrackingCorrectionDisposition.first.corrective_payroll_item.pay_period_id,
        accounting_only: true)
    end
  end

  context "a correction and ordinary work for the same employee" do
    let(:next_import) do
      make_import(next_period, -1, "correction", "NEXT", daily_lines: [
        { source_time_entry_id: "101", total_hours: -1, regular_hours: -1, overtime_hours: 0 },
        { source_time_entry_id: "102", line_key: "ordinary-next", source_kind: "current", source_time_entry_version: 0,
          original_work_date: "2026-10-20", original_week_start: "2026-10-18", total_hours: 2.5, regular_hours: 2.5, overtime_hours: 0 }
      ])
    end

    it "reviews only the selected negative line, preserves ordinary work and posts one accounting-only receipt" do
      frozen = next_import.raw_payload.deep_dup
      original = original_item.attributes
      preview = service.preview
      expect(preview[:deltas][:gross_pay]).to eq(-25)
      disposition = confirm(preview)
      expect(confirm(preview).id).to eq(disposition.id)
      expect(TimeTrackingCorrectionReceipt.where(time_tracking_correction_disposition: disposition).count).to eq(1)
      expect(TimeTracking::CorrectionCoverage.new(next_import).ordinary_employees.sole["regular_hours"]).to eq(2.5)
      result = TimeTracking::ApplyImportService.new(import: next_import, mappings: [], applied_by: actor).call
      expect(result[:errors]).to eq([])
      item = next_period.payroll_items.find_by!(employee: employee)
      item.calculate!
      expect(item.reload.gross_pay).to eq(62.5)
      expect(item.hours_worked).to eq(2.5)
      expect(TimeTracking::CorrectionCoverage.new(next_import).verify_complete!).to eq(true)
      expect(next_import.reload.raw_payload).to eq(frozen)
      expect(original_item.reload.attributes).to eq(original)
      expect(disposition.corrective_payroll_item.check_number).to be_nil
    end
  end

  it 'requires reason, acknowledgment and the same operator' do
    preview = service.preview
    expect { confirm(preview, reason: 'short') }.to raise_error(ArgumentError, /reason/)
    expect { confirm(preview, acknowledge_accounting_only: false) }.to raise_error(ArgumentError, /Acknowledge/)
    other = described_class.new(import: next_import, actor: create(:user, company: company), source_user_id: '42', source_time_entry_id: '101', line_key: '7:2500')
    expect { other.confirm!(preview_token: preview[:preview_token], reason: 'reviewed source correction', acknowledge_accounting_only: true) }.to raise_error(ArgumentError, /another operator/)
    expect(TimeTrackingCorrectionDisposition.count).to eq(0)
  end

  it 'rejects stale history and rolls back financial correction if outbox creation fails' do
    preview = service.preview
    original_item.update_columns(correction_reason: 'changed since preview')
    expect { confirm(preview) }.to raise_error(ArgumentError, /history changed/)
    fresh = service.preview
    allow(TimeTrackingCorrectionReceipt).to receive(:create!).and_raise(ActiveRecord::RecordInvalid)
    expect { confirm(fresh) }.to raise_error(ActiveRecord::RecordInvalid)
    expect(PayrollItem.where(correction_for_payroll_item_id: original_item.id).count).to eq(0)
    expect(TimeTrackingCorrectionDisposition.count).to eq(0)
  end

  it 'rejects changed source installation and remote frozen proof' do
    remote = next_import.raw_payload.deep_dup
    remote['employees'].first['adjustments'].first['source_time_entry_version'] = 2
    allow_any_instance_of(TimeTracking::Client).to receive(:payroll_batch).and_return(remote)
    expect { service.preview }.to raise_error(ArgumentError, /frozen source batch changed|checksum verification failed/)
    source.update!(expected_source_instance_id: SecureRandom.uuid)
    expect { service.preview }.to raise_error(ArgumentError, /installation identity changed/)
  end

  it 'rejects unmatched line keys, mixed rates and prior active corrections' do
    missing = described_class.new(import: next_import, actor: actor, source_user_id: '42', source_time_entry_id: '101', line_key: 'wrong')
    expect { missing.preview }.to raise_error(ArgumentError, /exact negative/)
    create(:employee_wage_rate, employee: employee, rate: 30)
    expect { service.preview }.to raise_error(ArgumentError, /rate or hours/)
    EmployeeWageRateVersion.where(employee_wage_rate_id: employee.employee_wage_rates.where.not(id: rate.id).select(:id)).delete_all
    employee.employee_wage_rates.where.not(id: rate.id).delete_all
    IssueCorrectivePaycheckService.issue!(original_pay_period: original_period, employee: employee,
      corrected_inputs: { hours_worked: 3 }, pay_date: next_period.pay_date, reason: 'earlier correction')
    expect { service.preview }.to raise_error(ArgumentError, /existing corrective/)
  end

  it "rejects foreign operators and checksum tampering" do
    preview = service.preview
    stranger = create(:user, company: create(:company), role: "admin")
    foreign = described_class.new(import: next_import, actor: stranger, source_user_id: "42", source_time_entry_id: "101", line_key: "7:2500")
    expect { foreign.preview }.to raise_error(ArgumentError, /payroll access to this company/)
    next_import.update_columns(external_batch_checksum: "f" * 64)
    expect { confirm(preview) }.to raise_error(ArgumentError, /provenance/)
    expect(TimeTrackingCorrectionDisposition.count).to eq(0)
  end

  it "uses a durable immutable outbox after source failure and replays the same signed command" do
    preview = service.preview
    disposition = confirm(preview)
    receipt = disposition.time_tracking_correction_receipt
    allow_any_instance_of(TimeTracking::Client).to receive(:record_accounting_correction_event).and_raise(TimeTracking::Client::Error, "Temporary source outage")
    expect { TimeTrackingCorrectionReceiptJob.new.perform(receipt.id) }.to raise_error(TimeTracking::Client::Error)
    expect(receipt.reload.delivered_at).to be_nil
    expect(receipt.last_error).to eq("Temporary source outage")
    expect(confirm(preview).id).to eq(disposition.id)
    allow_any_instance_of(TimeTracking::Client).to receive(:record_accounting_correction_event).with(**receipt.payload.deep_symbolize_keys).and_return({})
    TimeTrackingCorrectionReceiptJob.new.perform(receipt.id)
    expect(receipt.reload.delivered_at).to be_present
    expect(receipt.last_error).to be_nil
    expect { disposition.update_columns(reason: "alter immutable proof") }.to raise_error(ActiveRecord::ReadOnlyRecord)
    sql = "UPDATE time_tracking_correction_dispositions SET reason = 'alter immutable proof' WHERE id = #{Integer(disposition.id)}"
    expect { ApplicationRecord.connection.execute(sql) }.to raise_error(ActiveRecord::StatementInvalid, /append-only/)
  end

  it "holds supported replacement attention and financial replacement while allowing normal clearing" do
    disposition = confirm
    receipt = disposition.time_tracking_correction_receipt
    receipt.update!(delivered_at: Time.current)
    original = original_item.reload.attributes
    ytd = employee.ytd_totals_for(2026).attributes
    old_checks = original_item.check_events.order(:id).map(&:attributes)
    original_event_count = CheckReconciliationEvent.count
    attrs = { source_type: "payroll_item", source_id: original_item.id, event_type: "replacement_required",
      effective_on: database_guam_today.iso8601, reason: "Synthetic requested replacement",
      idempotency_key: SecureRandom.uuid }
    expect { CheckReconciliationEventService.new(company: company, actor: actor, attributes: attrs).call }
      .to raise_error(CheckReconciliationEventService::Error, /accounting correction/)
    expect {
      ApplicationRecord.transaction(requires_new: true) do
        CheckReconciliationEvent.insert_all!([ {
          company_id: company.id, pay_period_id: original_period.id, payroll_item_id: original_item.id,
          recorded_by_id: actor.id, event_type: attrs[:event_type], check_number: original_item.check_number,
          amount: original_item.net_pay, effective_on: attrs[:effective_on], reason: attrs[:reason],
          idempotency_key: attrs[:idempotency_key]
        } ])
      end
    }.to raise_error(ActiveRecord::StatementInvalid, /replacement is held.*source accounting correction/)
    expect(CheckReconciliationEvent.count).to eq(original_event_count)
    expect { ReplaceCheckService.preview(payroll_item: original_item, corrected_inputs: { hours_worked: 3 }) }
      .to raise_error(ReplaceCheckService::InvalidStateError, /accounting correction/)
    expect { ReplaceCheckService.replace!(payroll_item: original_item, corrected_inputs: { hours_worked: 3 },
      reason: "Synthetic requested replacement", actor: actor) }.to raise_error(ReplaceCheckService::InvalidStateError, /accounting correction/)
    replacement = ReplaceCheckService.new(payroll_item: original_item, corrected_inputs: { hours_worked: 3 },
      reason: "Synthetic previously reviewed replacement", actor: actor)
    # Model a replacement that passed its unlocked preview before the source
    # accounting posting; the locked guard must still hold financial mutation.
    allow(replacement).to receive(:validate_for_replace!).and_return(nil)
    expect { replacement.replace! }.to raise_error(ReplaceCheckService::InvalidStateError, /accounting correction/)
    expect(original_item.reload.attributes).to eq(original)
    expect(employee.ytd_totals_for(2026).reload.attributes).to eq(ytd)
    expect(original_item.check_events.order(:id).map(&:attributes)).to eq(old_checks)
    CheckReconciliationEventService.new(company: company, actor: actor, attributes: attrs.merge(event_type: "cleared",
      evidence_type: "bank_statement", evidence_reference: "Synthetic clearing evidence", idempotency_key: SecureRandom.uuid)).call
    expect(CheckReconciliationStatus.for(original_item.reload)).to eq("cleared")
    expect(disposition.reload.verified!).to eq(disposition)
    expect(receipt.reload.delivered_at).to be_present
  end

  it 'holds native voids after delivery so committed source accounting evidence cannot become stale' do
    disposition = confirm
    disposition.time_tracking_correction_receipt.update!(delivered_at: Time.current)
    item = disposition.corrective_payroll_item
    expect { PayPeriodCorrectionService.void!(authorization: AdminOverrideService.const_get(:ROLLBACK_AUTHORIZATION), pay_period: item.pay_period, actor: actor, reason: 'reviewing correction') }.to raise_error(PayPeriodCorrectionService::InvalidStateError, /source receipt can be reversed together/)
    expect { PayPeriodCorrectionService.void!(authorization: AdminOverrideService.const_get(:ROLLBACK_AUTHORIZATION), pay_period: original_period, actor: actor, reason: 'reviewing correction') }.to raise_error(PayPeriodCorrectionService::InvalidStateError, /source receipt can be reversed together/)
    expect { original_item.void!(user: actor, reason: 'reviewing correction') }.to raise_error(ArgumentError, /source receipt can be reversed together/)
    expect(item.reload).not_to be_voided
    expect(original_item.reload).not_to be_voided
    expect(original_item.check_events.where(event_type: 'voided')).not_to exist
    expect(PayrollPaymentMethodEligibility.new(original_item.reload).call[:reason]).to match(/accounting correction/)
    expect { PayrollPaymentMethodService.new(payroll_item: original_item, method: "direct_deposit", actor: actor,
      reason: "Synthetic requested payment retirement", confirm_not_paid: true, retire_existing_check: true,
      confirm_check_cancelled: true, cancellation_evidence_reference: "Synthetic cancellation request",
      expected_check_number: original_item.check_number).call }.to raise_error(PayrollPaymentMethodService::Error, /accounting correction/)
    expect(original_item.reload.effective_payment_delivery_method).to eq("paper_check")
    expect(original_item.check_events.where(event_type: "voided")).not_to exist
  end
  it "fetches the frozen source once outside locks and preserves committed replay when offline" do
    reviewed = service.preview
    client = TimeTracking::Client.new(source)
    allow(TimeTracking::Client).to receive(:new).and_return(client)
    financial_locks_entered = false
    allow(next_import.pay_period).to receive(:with_lock).and_wrap_original do |method, *args, &block|
      financial_locks_entered = true
      method.call(*args, &block)
    end
    expect(client).to receive(:payroll_batch).once do
      expect(financial_locks_entered).to eq(false)
      next_import.raw_payload
    end
    posted = confirm(reviewed)
    allow(client).to receive(:payroll_batch).and_raise(TimeTracking::Client::Error, "Source offline")
    expect(confirm(reviewed).id).to eq(posted.id)
  end

  it "rejects connection changes during the unlocked fetch before posting money" do
    reviewed = service.preview
    client = TimeTracking::Client.new(source)
    allow(TimeTracking::Client).to receive(:new).and_return(client)
    allow(client).to receive(:payroll_batch) do
      source.update!(base_url: "http://localhost:39876")
      next_import.raw_payload
    end
    expect { confirm(reviewed) }.to raise_error(ArgumentError, /connection or frozen import changed/)
    expect(TimeTrackingCorrectionDisposition.count).to eq(0)
  end

  describe "under a native_active period ownership fence (p4.02, #893)" do
    include PeriodOwnershipFenceHelpers
    include LiveLegacyLockTrace

    let(:guard_class) { Timekeeping::Cutover::LegacyContinuityGuard }
    # A fresh query each time: the ledger grows during an example.
    def ledger
      AuditLog.where(company_id: company.id, record_type: guard_class::LEDGER_RECORD_TYPE).order(:id).to_a
    end

    before { force_fence!(company, actor, state: "native_active", effective_on: Date.new(2026, 11, 1)) }

    it "issues the prior-period correction once through the guard and replays the same disposition" do
      preview = service.preview
      disposition = confirm(preview)

      expect(confirm(preview).id).to eq(disposition.id)
      expect(PayrollItem.where(correction_for_payroll_item_id: original_item.id).count).to eq(1)
      expect(ledger.map { |row| row.metadata["phase"] }).to eq(%w[started completed])
      expect(ledger.first.metadata).to include("action_type" => "correction", "target_obligation_key" => "payroll_item:#{original_item.id}",
        "period_start" => "2026-10-01", "period_end" => "2026-10-15", "evidence_sha256" => preview.fetch(:proof_digest))
      expect(ledger.last.metadata.fetch("outcome")).to include("status" => "applied", "correction_id" => disposition.id,
        "payroll_item_id" => disposition.corrective_payroll_item_id)
    end

    it "locks Organization and Company before the periods, the original paycheck and the fence" do
      preview = service.preview

      trace = row_lock_trace { confirm(preview) }

      expect_company_locked_first(trace, "pay_periods", "payroll_items")
    end

    it "refuses and undoes the correction when the work would move the clock" do
      preview = service.preview
      allow(guard_class).to receive(:clock_fingerprint).and_return("before", "after")

      expect { confirm(preview) }.to raise_error(ArgumentError, guard_class::MESSAGES.fetch("legacy_clock_reopen_forbidden"))
      expect(TimeTrackingCorrectionDisposition.count).to eq(0)
      expect(PayrollItem.where(correction_for_payroll_item_id: original_item.id)).not_to exist
    end

    it "refuses a second live correction payment on the same original paycheck" do
      preview = service.preview
      guard = guard_class.for_active_cutover(company)
      earlier = guard.build_request(action_type: "correction", target_obligation_key: "payroll_item:#{original_item.id}",
        period_start: original_period.start_date, period_end: original_period.end_date, idempotency_key: "earlier-payment-0001",
        evidence_sha256: "f" * 64)
      guard.process!(earlier) { { "status" => "applied" } }

      expect { confirm(preview) }.to raise_error(ArgumentError, guard_class::MESSAGES.fetch("duplicate_payment_blocked"))
      expect(TimeTrackingCorrectionDisposition.count).to eq(0)
    end
  end

  it "writes no cutover ledger rows for a company without a native_active fence" do
    confirm
    expect(AuditLog.where(company_id: company.id, record_type: Timekeeping::Cutover::LegacyContinuityGuard::LEDGER_RECORD_TYPE)).to be_empty
  end
end
