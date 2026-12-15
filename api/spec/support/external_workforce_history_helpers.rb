# frozen_string_literal: true

# Builds v1 external workforce snapshot bundles shaped like AIRE's real rows.
module ExternalWorkforceHistoryHelpers
  def aire_demo_company(name: "Harbor Finch Demo", organization: create(:organization))
    slug = "ewh-#{SecureRandom.hex(4)}"
    create(:company, organization: organization, name: name, payroll_environment: "live", demo: true, subdomain_slug: slug,
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => slug })
  end

  def enable_phone_clock_for!(company, actor)
    TenantScope.with_company(company.id) do
      ModuleSwitch.turn_on_for_demo!(company, Timekeeping::PhoneClock::SWITCH_KEY, actor: actor, expected_id: nil)
    end
  end

  def aire_worker(id, first_name:, last_name:, email: nil, is_active: true, terminated_at: nil, uuid: SecureRandom.uuid,
                  role: "employee", kiosk: true)
    {
      "id" => id, "clerk_id" => "user_aire_#{id}", "email" => email, "first_name" => first_name, "last_name" => last_name,
      "role" => role, "is_active" => is_active, "terminated_at" => terminated_at,
      "termination_effective_on" => terminated_at&.slice(0, 10), "payroll_integration_uuid" => uuid,
      "time_tracking_enabled" => kiosk, "kiosk_enabled" => kiosk, "created_at" => "2025-01-06T08:00:00.000Z"
    }
  end

  def aire_time_entry(id, user_id:, work_date: "2026-11-03", hours: "8.00")
    {
      "id" => id, "user_id" => user_id, "time_category_id" => 1, "work_date" => work_date, "hours" => hours,
      "clock_in_at" => "#{work_date}T22:00:00.000Z", "clock_out_at" => "#{work_date}T06:30:00.000Z",
      "break_minutes" => 30, "entry_method" => "clock", "status" => "completed", "approval_status" => "approved",
      "approved_by_id" => 1, "overtime_status" => "none", "lock_version" => 2,
      "description" => "Front desk — café \"line\"\n"
    }
  end

  def aire_leave_request(id, user_id:, leave_type: "other", status: "pending")
    { "id" => id, "user_id" => user_id, "leave_type" => leave_type, "start_date" => "2026-12-22",
      "end_date" => "2026-12-23", "status" => status, "reason" => "Family", "lock_version" => 0 }
  end

  def aire_calendar_period(id, external_pay_period_id:, start_date: "2026-11-01", end_date: "2026-11-15",
                           pay_date: "2026-11-20", payroll_batch_id: nil)
    {
      "id" => id, "external_pay_period_id" => external_pay_period_id.to_s,
      "start_date" => start_date, "end_date" => end_date, "pay_date" => pay_date,
      "cutoff_at" => "#{end_date}T23:59:00.000Z", "time_zone" => "Pacific/Guam",
      "schedule_version" => 1, "publication_id" => SecureRandom.uuid,
      "request_checksum" => ExternalWorkforceHistory::Contract.sha256("cal-#{id}"),
      "status" => "finalized", "payroll_batch_id" => payroll_batch_id
    }
  end

  def aire_payroll_batch(id, public_id: "batch_2026_11_01", start_date: "2026-11-01", end_date: "2026-11-15",
                         inner_payload: { "entries" => [ { "id" => 1, "hours" => "8.00" } ] }, checksum: nil,
                         canonical_payload_json: nil)
    computed = checksum || ExternalWorkforceHistory::Contract.sha256(
      canonical_payload_json || ExternalWorkforceHistory::Contract.canonical_json(inner_payload)
    )
    {
      "id" => id, "public_id" => public_id, "start_date" => start_date, "end_date" => end_date,
      "cutoff_at" => "#{end_date}T23:59:00.000Z", "finalized_at" => "#{end_date}T23:59:30.000Z",
      "schema_version" => "2.0", "checksum" => computed, "payload" => inner_payload,
      "canonical_payload_json" => canonical_payload_json,
      "summary" => { "total_hours" => "40.00" }, "issues" => {}
    }.compact
  end

  def aire_payroll_batch_entry(id, payroll_batch_id:, source_user_id:, source_time_entry_id: 501,
                               work_date: "2026-11-03", week_start: "2026-11-02", source_kind: "current",
                               total_hours: "8.00", regular_hours: "8.00", overtime_hours: "0.00",
                               effective_rate_cents: 2200, source_user_uuid: nil)
    {
      "id" => id, "payroll_batch_id" => payroll_batch_id, "source_time_entry_id" => source_time_entry_id,
      "source_user_id" => source_user_id, "source_user_uuid" => source_user_uuid,
      "work_date" => work_date, "week_start" => week_start,
      "total_hours" => total_hours, "regular_hours" => regular_hours, "overtime_hours" => overtime_hours,
      "effective_rate_cents" => effective_rate_cents, "source_kind" => source_kind,
      "line_key" => "#{source_kind}:#{source_time_entry_id}:#{work_date}", "snapshot" => {}
    }
  end

  def aire_payroll_batch_exclusion(id, payroll_batch_id:, source_user_id:, source_time_entry_id: 502,
                                   reason: "pending_approval", held_total_hours: "4.00",
                                   held_regular_hours: "4.00", held_overtime_hours: "0.00",
                                   first_excluded_batch_public_id: "batch_2026_11_01")
    {
      "id" => id, "payroll_batch_id" => payroll_batch_id, "source_time_entry_id" => source_time_entry_id,
      "source_user_id" => source_user_id, "reason" => reason,
      "held_total_hours" => held_total_hours, "held_regular_hours" => held_regular_hours,
      "held_overtime_hours" => held_overtime_hours,
      "first_excluded_batch_public_id" => first_excluded_batch_public_id,
      "snapshot" => { "work_date" => "2026-11-05" }
    }
  end

  def aire_batch_processing_event(id, payroll_batch_id:, external_pay_period_id:, status: "committed",
                                  event_id: "evt_batch_#{id}")
    {
      "id" => id, "payroll_batch_id" => payroll_batch_id, "event_id" => event_id,
      "status" => status, "external_system" => "cornerstone_payroll",
      "external_pay_period_id" => external_pay_period_id.to_s,
      "occurred_at" => "2026-11-18T10:00:00.000Z", "metadata" => {}
    }
  end

  def aire_entry_processing_event(id, payroll_batch_id:, source_time_entry_id: 501, source_user_uuid: nil,
                                  external_pay_period_id:, external_payroll_item_id: "9001",
                                  status: "paid", payment_method: "check", payment_reference: "CHK-1042")
    {
      "id" => id, "payroll_batch_id" => payroll_batch_id, "event_id" => "evt_entry_#{id}",
      "source_time_entry_id" => source_time_entry_id, "source_user_uuid" => source_user_uuid,
      "status" => status, "external_system" => "cornerstone_payroll",
      "external_pay_period_id" => external_pay_period_id.to_s,
      "external_payroll_item_id" => external_payroll_item_id.to_s,
      "payment_method" => payment_method, "payment_reference" => payment_reference,
      "occurred_at" => "2026-11-20T09:00:00.000Z", "metadata" => {},
      "contract_version" => "2.0", "source_line_key" => "current:#{source_time_entry_id}:2026-11-03",
      "source_kind" => "current", "total_hours" => "8.00", "regular_hours" => "8.00", "overtime_hours" => "0.00"
    }
  end

  def aire_obligation_correction(id, payroll_batch_entry_id:, predecessor_event_id: 10,
                                 successor_pay_period_id:, successor_payroll_item_id: "9010",
                                 batch_checksum: nil, request_digest: nil)
    command = {
      "contract" => "payroll_obligation_correction_v1",
      "command_id" => "cmd_corr_#{id}",
      "source_instance_id" => "aire-staging",
      "batch_checksum" => batch_checksum,
      "source_work_date" => "2026-11-03",
      "predecessor" => { "hours" => "8.00" },
      "successor" => { "hours" => "9.50" },
      "financial_assertion" => { "delta_hours" => "1.50" }
    }.compact
    {
      "id" => id, "payroll_batch_entry_id" => payroll_batch_entry_id,
      "predecessor_event_id" => predecessor_event_id,
      "command_id" => "cmd_corr_#{id}",
      "request_digest" => request_digest || ExternalWorkforceHistory::Contract.sha256(
        ExternalWorkforceHistory::Contract.canonical_json(command)
      ),
      "external_system" => "cornerstone_payroll",
      "successor_pay_period_id" => successor_pay_period_id.to_s,
      "successor_payroll_item_id" => successor_payroll_item_id.to_s,
      "command" => command, "created_at" => "2026-11-22T12:00:00.000Z"
    }
  end

  def aire_settlement_case(id, origin_payroll_batch_id:, source_user_id:, source_time_entry_id: 502,
                           origin_payroll_batch_exclusion_id: nil, status: "open",
                           destination_kind: "unassigned", target_external_pay_period_id: nil,
                           held_total_hours: "4.00", original_work_date: "2026-11-05",
                           public_id: SecureRandom.uuid)
    {
      "id" => id, "public_id" => public_id, "source_time_entry_id" => source_time_entry_id,
      "source_time_entry_version" => 1, "source_user_id" => source_user_id,
      "origin_payroll_batch_id" => origin_payroll_batch_id,
      "origin_payroll_batch_exclusion_id" => origin_payroll_batch_exclusion_id,
      "origin_reason" => "pending_approval", "original_work_date" => original_work_date,
      "held_total_hours" => held_total_hours, "destination_kind" => destination_kind,
      "target_external_pay_period_id" => target_external_pay_period_id&.to_s,
      "owner_role" => "aire_admins", "action_due_on" => "2026-11-25",
      "status" => status, "source_snapshot" => {}
    }
  end

  def aire_payment_attestation(id, user_id:, time_entry_id: 503, status: "pending_evidence",
                               work_date: "2026-11-06", hours: "3.50", resolution_evidence: {},
                               resolved_at: nil, resolution_reason: nil, source_user_uuid: SecureRandom.uuid)
    {
      "id" => id, "time_entry_id" => time_entry_id, "user_id" => user_id,
      "recorded_by_id" => 1, "source_user_uuid" => source_user_uuid,
      "source_time_entry_version" => 1, "work_date" => work_date, "hours" => hours,
      "status" => status, "reason" => "Off-cycle manual check",
      "attested_at" => "2026-11-20T15:00:00.000Z", "resolution_evidence" => resolution_evidence,
      "resolved_at" => resolved_at, "resolution_reason" => resolution_reason
    }.compact
  end

  def aire_manual_allocation(id, user_id:, time_entry_id: 504, status: "committed",
                             work_date: "2026-11-07", pay_date: "2026-11-20",
                             regular_hours: "4.00", overtime_hours: "0.00",
                             external_pay_period_id: nil, payment_method: "check",
                             payment_reference: nil, issued_at: nil, voided_at: nil,
                             payment_cancelled_at: nil, reason: "Manual off-cycle adjustment")
    {
      "id" => id, "user_id" => user_id, "time_entry_id" => time_entry_id,
      "status" => status, "work_date" => work_date, "pay_date" => pay_date,
      "regular_hours" => regular_hours, "overtime_hours" => overtime_hours,
      "external_pay_period_id" => external_pay_period_id&.to_s,
      "payment_method" => payment_method, "payment_reference" => payment_reference,
      "issued_at" => issued_at, "voided_at" => voided_at,
      "payment_cancelled_at" => payment_cancelled_at, "reason" => reason
    }.compact
  end

  def aire_pay_document_delivery(id, user_id:, origin: "sender", email_status: "sent")
    {
      "id" => id, "user_id" => user_id, "sent_by_id" => 1, "origin" => origin,
      "recipient_email" => "ana@harborfinch.test", "recipient_kind" => "on_file",
      "expires_at" => "2026-11-23T12:00:00.000Z", "max_downloads_per_document" => 3,
      "email_status" => email_status, "emailed_at" => "2026-11-20T12:00:00.000Z",
      "former_staff_access" => false
    }
  end

  def aire_pay_document_item(id, pay_document_delivery_id:, reference: "stmt-2026-11-15",
                             document_date: "2026-11-20", period_start: "2026-11-01",
                             period_end: "2026-11-15", download_count: 1)
    {
      "id" => id, "pay_document_delivery_id" => pay_document_delivery_id,
      "kind" => "pay_statement", "reference" => reference,
      "document_date" => document_date, "period_start" => period_start, "period_end" => period_end,
      "position" => 0, "download_count" => download_count
    }
  end

  def aire_pay_document_request(id, user_id:, status: "open", document_date: "2026-11-20", reference: nil)
    {
      "id" => id, "user_id" => user_id, "source" => "kiosk", "document_kind" => "pay_statement",
      "scope" => "latest", "document_reference" => reference, "document_date" => document_date,
      "recipient_kind" => "on_file", "status" => status
    }
  end

  def bundle_record(record_type, payload)
    canonical = ExternalWorkforceHistory::Contract.canonical_json(payload)
    { "record_type" => record_type, "source_id" => payload.fetch("id").to_s,
      "payload_sha256" => ExternalWorkforceHistory::Contract.sha256(canonical), "payload" => payload }
  end

  def write_bundle(dir, records:, snapshot_key: "aire-full-2026-12-07", chunk_size: 2, overrides: {})
    FileUtils.mkdir_p(dir)
    chunks = records.each_slice(chunk_size).to_a
    chunks.each_with_index do |chunk, index|
      File.write(File.join(dir, format("chunk-%04d.json", index)), JSON.pretty_generate({ "chunk_index" => index, "records" => chunk }))
    end
    counts = records.group_by { |record| record["record_type"] }.transform_values(&:size)
    manifest = {
      "contract" => ExternalWorkforceHistory::Contract::CONTRACT,
      "contract_version" => 1,
      "source_system" => "aire",
      "snapshot_key" => snapshot_key,
      "exported_at" => "2026-12-07T09:00:00Z",
      "source_instance" => "aire-staging",
      "source_revision" => "0123abcd",
      "record_counts" => counts,
      "record_total" => records.size,
      "bundle_sha256" => ExternalWorkforceHistory::Contract.bundle_sha256(
        records.map { |record| [ record["record_type"], record["source_id"], record["payload_sha256"] ] }
      ),
      "chunks" => chunks.each_with_index.map do |chunk, index|
        { "index" => index, "path" => format("chunk-%04d.json", index), "record_count" => chunk.size }
      end
    }.merge(overrides)
    File.write(File.join(dir, "manifest.json"), JSON.pretty_generate(manifest))
    manifest
  end
end
