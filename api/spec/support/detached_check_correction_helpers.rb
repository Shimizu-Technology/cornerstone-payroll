# frozen_string_literal: true

require_relative "period_ownership_fence_helpers"

# Fixtures for p5.04 (#901): a committed legacy AIRE paper check, issued while
# AIRE was connected, before the native cutover, whose AIRE source is then
# turned off, with a verified retained AIRE snapshot. All fictional.
module DetachedCheckCorrectionHelpers
  FLAG = Timekeeping::Retirement::DetachedCheckCorrectionGate::FLAG
  CUTOVER_ON = Date.new(2026, 10, 16)

  LegacyCheck = Struct.new(:company, :admin, :period, :employee, :item, :source, :import, :allocation, :snapshot,
    :receipts, keyword_init: true)

  def enable_detached_gate!(value = "true")
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with(FLAG).and_return(value)
  end

  def build_legacy_check!(company: create(:company, next_check_number: 9001), net_pay: 512.34, delivered: true,
    acknowledged: true, detach: true, check_number: "9000", fence: true)
    admin = create(:user, company: company, organization: company.organization, role: "admin")
    period = create(:pay_period, :committed, company: company, start_date: Date.new(2026, 10, 1), end_date: Date.new(2026, 10, 15),
      pay_date: Date.new(2026, 10, 20))
    employee = create(:employee, company: company)
    item = create(:payroll_item, :with_check, pay_period: period, employee: employee, company: company, check_number: check_number,
      payment_delivery_method: "paper_check", hours_worked: 5, overtime_hours: 1, net_pay: net_pay, gross_pay: 600,
      total_deductions: (600 - net_pay).round(2))
    instance_id = SecureRandom.uuid
    source = create(:time_tracking_source, company: company, source_type: "aire_services",
      expected_source_instance_id: instance_id, source_protocol: "shimizu_time_payroll", source_protocol_version: "1.0",
      identity_verified_at: Time.current, source_capabilities: TimeTracking::Connector::AIRE_CAPABILITIES + [ "payment_cancellation_v1" ])
    import = create(:time_tracking_import, :finalized_aire_batch, pay_period: period, time_tracking_source: source, status: "applied",
      raw_payload: { "integration" => { "protocol" => "shimizu_time_payroll", "protocol_version" => "1.0",
        "source_instance_id" => instance_id, "source_type" => "aire_services", "capabilities" => %w[finalized_batch_v2] } })
    allocation = TimeTrackingEntryAllocation.create!(company: company, time_tracking_source: source,
      time_tracking_import: import, pay_period: period, payroll_item: item, employee: employee,
      source_user_id: "91", source_user_uuid: SecureRandom.uuid, source_time_entry_id: "41",
      line_key: "flight:41", source_kind: "current", original_work_date: period.start_date,
      total_hours: 6, regular_hours: 5, overtime_hours: 1)
    item.mark_package_prepared!(user: admin)
    item.check_events.create!(event_type: "delivered", check_number: item.check_number, user: admin) if delivered
    receipts = item.aire_payroll_entry_acknowledgements.order(:id).to_a
    receipts.each { |receipt| receipt.mark_delivered!(at: Time.current) } if acknowledged
    force_fence!(company, admin, state: "native_active", generation: 1, effective_on: CUTOVER_ON) if fence
    source.update!(active: false) if detach
    LegacyCheck.new(company: company, admin: admin, period: period, employee: employee, item: item.reload, source: source,
      import: import, allocation: allocation, snapshot: verified_snapshot!(company, admin), receipts: receipts)
  end

  # A verified retained AIRE snapshot, with any receipt records given.
  # time_entries: retained AIRE time_entry payloads, each with its "id".
  def verified_snapshot!(company, admin, records: [], time_entries: [])
    TenantScope.with_company(company.id) do
      snapshot = ExternalWorkforceSnapshot.create!(company: company, source_system: "aire", snapshot_key: "p504-#{SecureRandom.hex(6)}",
        contract_version: 1, bundle_sha256: SecureRandom.hex(32), manifest_canonical: "{}", manifest_sha256: Digest::SHA256.hexdigest("{}"),
        expected_record_count: records.size + time_entries.size, started_by_user: admin, last_attempt_at: Time.current)
      time_entries.each do |payload|
        canonical = ExternalWorkforceHistory::Contract.canonical_json(payload)
        ExternalWorkforceSnapshotRecord.create!(company: company, snapshot: snapshot, source_system: "aire", record_type: "time_entry",
          source_id: payload.fetch("id").to_s, canonical_payload: canonical, payload_sha256: Digest::SHA256.hexdigest(canonical),
          payload_bytesize: canonical.bytesize, chunk_index: 0)
      end
      records.each_with_index do |payload, index|
        canonical = JSON.generate(payload)
        ExternalWorkforceSnapshotRecord.create!(company: company, snapshot: snapshot, source_system: "aire",
          record_type: "payroll_entry_processing_event", source_id: "evt-#{index}-#{SecureRandom.hex(3)}",
          canonical_payload: canonical, payload_sha256: Digest::SHA256.hexdigest(canonical), payload_bytesize: canonical.bytesize,
          chunk_index: 0)
      end
      snapshot.update!(status: "completed", completed_at: Time.current)
      snapshot.update!(status: "verified", verified_at: Time.current, verified_by_user: admin)
      snapshot
    end
  end

  # Valid bank stop-payment proof for the check as it stands.
  def stop_payment_params(check, **overrides)
    {
      proof_kind: "bank_stop_payment_confirmed", pending_presentment_disposition: "none_confirmed_by_bank",
      evidence_reference: "BANK-STOP-#{SecureRandom.hex(3)}", confirmed_on: PayrollBusinessClock.today.iso8601,
      stop_payment_expires_on: (PayrollBusinessClock.today + 180).iso8601, external_workforce_snapshot_id: check.snapshot.id.to_s,
      original_check_number: check.item.check_number, original_amount_cents: (check.item.net_pay.to_d * 100).to_i.to_s,
      reason: "Employee reported the check lost; bank stop placed", idempotency_key: "p504-#{SecureRandom.hex(8)}"
    }.merge(overrides)
  end

  # Bank clearing evidence for the paycheck's check (or another number).
  def reconcile!(item, type, check_number: item.check_number, actor: item.company.organization.users.first)
    CheckReconciliationEvent.create!(company: item.company, pay_period: item.pay_period, payroll_item: item, recorded_by: actor,
      event_type: type, check_number: check_number, amount: item.net_pay, effective_on: PayrollBusinessClock.today,
      idempotency_key: "#{type}-#{SecureRandom.hex(4)}", evidence_type: "bank_statement",
      evidence_reference: "Synthetic #{type} evidence", reason: "Synthetic bank clearing review")
  end

  # The highest company and tax table IDs before a non-transactional example.
  def committed_floor
    { companies: Company.maximum(:id).to_i, tax_tables: TaxTable.maximum(:id).to_i }
  end

  # Removes everything a non-transactional example committed after the floor:
  # each company created (a fixture's own and any its factories made), its
  # organization and users, and new tax tables. Append-only evidence included:
  # user triggers and foreign keys are off for this one cleanup transaction
  # only (session_replication_role, test databases only).
  def purge_committed_rows!(floor)
    connection = ApplicationRecord.connection
    companies = Company.where("id > ?", floor.fetch(:companies)).to_a
    ids = {
      "company_id" => companies.map(&:id), "payroll_item_id" => PayrollItem.where(company_id: companies.map(&:id)).ids,
      "pay_period_id" => PayPeriod.where(company_id: companies.map(&:id)).ids,
      "employee_id" => Employee.where(company_id: companies.map(&:id)).ids,
      "tax_table_id" => TaxTable.where("id > ?", floor.fetch(:tax_tables)).ids
    }
    organizations = companies.filter_map(&:organization_id).uniq
    connection.transaction do
      connection.execute("SET LOCAL session_replication_role = replica")
      columns = connection.select_rows(<<~SQL)
        SELECT c.table_name, c.column_name FROM information_schema.columns c
        JOIN information_schema.tables t ON t.table_schema = c.table_schema AND t.table_name = c.table_name
        WHERE c.table_schema = current_schema() AND t.table_type = 'BASE TABLE' AND c.column_name IN (#{ids.keys.map { |key| connection.quote(key) }.join(', ')})
      SQL
      columns.each do |table, column|
        next if ids.fetch(column).empty?

        connection.execute("DELETE FROM #{connection.quote_table_name(table)} WHERE #{connection.quote_column_name(column)} IN (#{ids.fetch(column).join(', ')})")
      end
      connection.execute("DELETE FROM tax_tables WHERE id IN (#{ids.fetch('tax_table_id').join(', ')})") if ids.fetch("tax_table_id").any?
      if organizations.any?
        connection.execute("DELETE FROM users WHERE organization_id IN (#{organizations.join(', ')})")
        connection.execute("DELETE FROM organizations WHERE id IN (#{organizations.join(', ')})")
      end
      connection.execute("DELETE FROM companies WHERE id IN (#{ids.fetch('company_id').join(', ')})") if ids.fetch("company_id").any?
    end
  end

  # A verified snapshot's AIRE entry-processing event for an original
  # receipt, every per-line field stated.
  def snapshot_event(receipt, item)
    { "event_id" => receipt.event_id, "status" => receipt.status, "external_payroll_item_id" => item.id.to_s,
      "source_time_entry_id" => receipt.source_time_entry_id, "source_line_key" => receipt.source_line_key,
      "source_user_uuid" => receipt.source_user_uuid, "regular_hours" => receipt.regular_hours.to_s("F"),
      "overtime_hours" => receipt.overtime_hours.to_s("F"), "total_hours" => receipt.total_hours.to_s("F"),
      "source_kind" => receipt.source_kind, "payment_method" => "paper_check", "payment_reference" => item.check_number }
  end

  # A manual AIRE allocation on the paycheck, in the given state.
  def insert_manual_allocation!(item, source:, created_by:, status: "committed", regular_hours: 2)
    TimeTrackingManualAllocation.insert!({ company_id: item.company_id, time_tracking_source_id: source.id,
      pay_period_id: item.pay_period_id, payroll_item_id: item.id, employee_id: item.employee_id, created_by_id: created_by.id,
      source_user_uuid: SecureRandom.uuid, source_time_entry_id: "77", source_time_entry_version: 1,
      original_work_date: item.pay_period.start_date, regular_hours: regular_hours, overtime_hours: 0, status: status,
      reconciliation_note: "Synthetic manual work on the retired source", commit_command_id: SecureRandom.uuid,
      issue_command_id: SecureRandom.uuid, void_command_id: SecureRandom.uuid, created_at: Time.current, updated_at: Time.current })
  end

  def reissue!(check, actor: check.admin, **params)
    Timekeeping::Retirement::DetachedCheckReissueService.new(payroll_item: PayrollItem.find(check.item.id), actor: actor,
      params: stop_payment_params(check, **params)).call
  end
end

# The exact source correction fixture with the source as an AIRE
# installation: a committed legacy payroll whose check is issued and
# acknowledged while AIRE is connected (issue_original_check!).
RSpec.shared_context "detached AIRE correction fixtures" do
  include_context "exact source correction fixtures"

  let(:original_payment_state) { "unprepared" }
  let(:source) do
    create(:time_tracking_source, company: company, source_type: "aire_services", expected_source_instance_id: instance_id,
      source_protocol: "shimizu_time_payroll", source_protocol_version: "1.0", identity_verified_at: Time.current,
      cutoff_enforcement_starts_on: Date.new(2026, 10, 1),
      source_capabilities: %w[finalized_batch_v2 exact_line_receipts_v2 payroll_obligation_correction_v1 payment_cancellation_v1])
  end

  # The shared fixture's import, as the AIRE installation sends it.
  def make_import(period, hours, _kind, batch_id, status: "previewed")
    raw = build_aire_batch_payload(batch_id: batch_id, start_date: period.start_date.iso8601, end_date: period.end_date.iso8601)
    raw["source"] = "aire_services"
    raw["integration"] = { "protocol" => "shimizu_time_payroll", "protocol_version" => "1.0",
      "source_instance_id" => instance_id, "source_type" => "aire_services", "capabilities" => %w[finalized_batch_v2 exact_line_receipts_v2] }
    raw["exclusions"] = []
    row = raw["employees"].first
    row["source_user_uuid"] = user_uuid
    line = row["adjustments"].first
    line.merge!("source_user_uuid" => user_uuid, "source_kind" => "current", "source_time_entry_version" => 0)
    %w[total_hours regular_hours].each { |key| row[key] = hours; line[key] = hours; raw["summary"][key] = hours }
    raw["summary"].merge!("exclusion_count" => 0, "current_count" => 1, "correction_count" => 0)
    raw["issues"].merge!("pending_approval_count" => 0, "negative_adjustment_count" => 0)
    raw["export"]["checksum"] = TimeTracking::CanonicalPayload.checksum(raw.except("export"))
    processed = TimeTracking::BatchImportPreviewService.new(pay_period: period, source: source).send(:process, raw, workweek: workweek)
    create(:time_tracking_import, pay_period: period, time_tracking_source: source, status: status,
      external_batch_id: batch_id, external_batch_checksum: raw["export"]["checksum"],
      source_payload_hash: raw["export"]["checksum"], contract_version: "2.0", source_cutoff_at: Time.iso8601(raw["cutoff_at"]),
      raw_payload: raw, processed_payload: processed)
  end

  # Prepared, delivered and acknowledged by AIRE while connected, before
  # the native cutover on October 16.
  def issue_original_check!
    allocation
    original_item.mark_package_prepared!(user: actor)
    original_item.check_events.create!(event_type: "delivered", check_number: original_item.check_number, user: actor)
    original_item.aire_payroll_entry_acknowledgements.find_each { |receipt| receipt.mark_delivered!(at: Time.current) }
    force_fence!(company, actor, state: "native_active", generation: 1, effective_on: Date.new(2026, 10, 16))
  end
end

RSpec.configure do |config|
  config.include DetachedCheckCorrectionHelpers, :detached_check_corrections
  config.include PeriodOwnershipFenceHelpers, :detached_check_corrections
end
