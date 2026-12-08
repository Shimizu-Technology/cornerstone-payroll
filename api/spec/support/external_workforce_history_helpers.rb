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
