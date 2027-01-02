# frozen_string_literal: true

require "rails_helper"

RSpec.describe Timekeeping::Cutover::ActivationEvidencePacket do
  let(:payroll_sha) { "a" * 40 }
  let(:external_sha) { "b" * 40 }
  let(:shadow_sha256) { "c" * 64 }
  let(:effective_on) { Date.new(2027, 1, 1) }
  let(:recorded_at) { Time.utc(2026, 12, 15, 1, 30, 0) }

  let(:readiness_checks) do
    {
      "release_and_date_pinning" => {
        "passed" => true,
        "code" => "ok",
        "company_active" => true,
        "company_operating" => true,
        "company_practice_copy" => false,
        "payroll_release_sha" => payroll_sha,
        "external_release_sha" => external_sha,
        "native_effective_on" => effective_on.iso8601,
        "business_timezone" => "Pacific/Guam",
        "shadow_report_sha256" => shadow_sha256,
        "shadow_report_pay_period_id" => 15,
        "shadow_exact_match_count" => 10,
        "shadow_explained_diff_count" => 0,
        "shadow_unexplained_diff_count" => 0
      },
      "no_boundary_spanning_pay_periods" => {
        "passed" => true,
        "code" => "ok",
        "spanning_pay_period_count" => 0,
        "spanning_pay_period_ids" => []
      },
      "no_open_native_shifts" => {
        "passed" => true,
        "code" => "ok",
        "open_shift_count" => 0,
        "open_shift_ids" => []
      },
      "phone_clock_and_kiosk_readiness" => {
        "passed" => true,
        "code" => "ok",
        "blockers" => [],
        "phone_clock_allowed_for_company" => true,
        "phone_clock_switch_open" => true,
        "phone_clock_module_switch_id" => 7,
        "employee_portal_enabled" => true,
        "eligible_phone_clock_worker_count" => 2,
        "active_site_count" => 1,
        "usable_kiosk_device_count" => 1,
        "usable_kiosk_device_ids" => [ 3 ],
        "active_kiosk_worker_count" => 2,
        "waiting_legacy_pin_worker_count" => 0,
        "kiosk_identification_mode" => "pin_only",
        "boundary_date_unlocked" => true,
        "blocking_period_lock_id" => nil,
        "cutoff_controls_switch_open" => true,
        "verified_external_snapshot_ids" => [],
        "active_external_source_count" => 1
      },
      "period_ownership_fence_ready" => {
        "passed" => true,
        "code" => "ok",
        "fence_installed" => true,
        "fence_id" => 12,
        "fence_state" => "native_active",
        "activation_generation" => 2,
        "fence_native_effective_on" => effective_on.iso8601
      },
      "unique_payment_owners" => {
        "passed" => true,
        "code" => "ok",
        "total_obligations" => 2,
        "uniquely_owned_count" => 2,
        "legacy_last_payroll_count" => 1,
        "native_payroll_count" => 1,
        "unowned_count" => 0,
        "doubly_owned_count" => 0,
        "unowned_obligation_ids" => [],
        "doubly_owned_obligation_ids" => []
      }
    }
  end

  let(:rehearsal_proof) do
    {
      "passed" => true,
      "savepoint_rolled_back" => true,
      "fence_mode" => "live_p3_16_fence",
      "scenarios" => {
        "phone_and_kiosk_boundary_acceptance" => {
          "passed" => true,
          "status" => "passed",
          "code" => "ok",
          "work_date" => effective_on.iso8601,
          "phone" => {
            "passed" => true,
            "status_code" => 201,
            "capture_channel" => "phone",
            "employee_id" => 101,
            "work_date" => effective_on.iso8601,
            "duplicate_replay_status" => 201,
            "duplicate_replayed" => true,
            "conflicting_payload_status" => 409
          },
          "kiosk" => {
            "passed" => true,
            "status_code" => 201,
            "capture_channel" => "kiosk",
            "kiosk_device_id" => 3,
            "site_id" => 4,
            "employee_id" => 101,
            "work_date" => effective_on.iso8601,
            "duplicate_replay_status" => 201,
            "duplicate_replayed" => true,
            "conflicting_payload_status" => 409
          }
        },
        "retired_external_path_refusal" => {
          "passed" => true,
          "status" => "passed",
          "code" => "ok",
          "expected_refusal_code" => "period_owned_by_native_timekeeping",
          "new_period_write_refused" => true,
          "new_period_write_status" => 409,
          "spanning_write_refused" => true,
          "spanning_write_status" => 409,
          "legacy_period_allowed" => true,
          "zero_external_writes" => true
        },
        "delayed_external_event_recovery" => {
          "passed" => true,
          "status" => "passed",
          "code" => "ok",
          "native_period_delayed_event" => {
            "passed" => true,
            "status" => "passed",
            "start_date" => "2027-01-01",
            "end_date" => "2027-01-15",
            "rejected_fail_closed" => true,
            "status_code" => 409,
            "refusal_code" => "period_owned_by_native_timekeeping",
            "zero_payroll_mutation" => true
          },
          "legacy_period_delayed_event" => {
            "passed" => true,
            "status" => "passed",
            "code" => "ok",
            "receiver_exercised" => true,
            "start_date" => "2026-12-17",
            "end_date" => "2026-12-31",
            "first_delivery_created" => true,
            "duplicate_delivery_replayed_idempotently" => true,
            "conflicting_replay_status" => 409
          }
        },
        "duplicate_and_stale_request_fencing" => {
          "passed" => true,
          "status" => "passed",
          "code" => "ok",
          "activation_generation" => 2,
          "duplicate_replay_replayed" => true,
          "conflicting_payload_status" => 409,
          "conflicting_payload_code" => "request_id_reused",
          "stale_generation_status" => 409,
          "stale_generation_code" => "stale_fence_generation"
        },
        "pending_obligations_invariant" => {
          "passed" => true,
          "status" => "passed",
          "code" => "ok",
          "uniquely_owned_count" => 2,
          "unowned_count" => 0,
          "doubly_owned_count" => 0,
          "preexisting_owners_preserved" => true
        },
        "zero_persisted_side_effects" => {
          "passed" => true,
          "status" => "passed",
          "code" => "ok",
          "watched_table_count" => 18,
          "table_diff_count" => 0,
          "table_diffs" => {},
          "outbound_mail_delta" => 0,
          "enqueued_job_delta" => 0,
          "transaction_depth_restored" => true
        }
      }
    }
  end

  let(:payment_owners) do
    [
      {
        "obligation_id" => "pay_period:20",
        "obligation_type" => "pay_period",
        "record_id" => 20,
        "owner" => "native_payroll",
        "paying_path_count" => 1,
        "paying_paths" => [
          { "owner" => "native_payroll", "path_kind" => "pay_period_boundary", "path_id" => "pay_period:20" }
        ]
      },
      {
        "obligation_id" => "non_employee_check:10",
        "obligation_type" => "non_employee_check",
        "record_id" => 10,
        "owner" => "legacy_last_payroll",
        "paying_path_count" => 1,
        "paying_paths" => [
          { "owner" => "legacy_last_payroll", "path_kind" => "explicit_owner_assignment", "path_id" => "non_employee_check:10" }
        ],
        "amount" => BigDecimal("250.50")
      }
    ]
  end

  def build_packet(**overrides)
    described_class.build(
      company_id: 42,
      payroll_release_sha: payroll_sha,
      external_release_sha: external_sha,
      native_effective_on: effective_on,
      shadow_report_sha256: shadow_sha256,
      readiness_checks: readiness_checks,
      rehearsal_proof: rehearsal_proof,
      payment_owners: payment_owners,
      live_activation_ready: true,
      recorded_at_utc: recorded_at,
      **overrides
    )
  end

  describe ".build and .verify!" do
    it "canonicalizes keys, converts BigDecimal/Date/Time values, seals with SHA-256, and verifies cleanly" do
      packet = build_packet

      expect(packet["contract"]).to eq(described_class::CONTRACT)
      expect(packet["contract_version"]).to eq(described_class::CONTRACT_VERSION)
      expect(packet["company_id"]).to eq(42)
      expect(packet["business_timezone"]).to eq("Pacific/Guam")
      expect(packet["native_effective_on"]).to eq("2027-01-01")
      expect(packet["recorded_at_utc"]).to eq("2026-12-15T01:30:00Z")
      expect(packet["packet_sha256"]).to match(/\A[0-9a-f]{64}\z/)
      expect(packet["payment_owners"].map { |entry| entry["obligation_id"] }).to eq([ "non_employee_check:10", "pay_period:20" ])
      expect(packet["payment_owners"].first["amount"]).to eq("250.5")

      expect(described_class.verify!(packet)).to be(true)
      expect(described_class.verify!(JSON.generate(packet))).to be(true)
    end

    it "produces the exact same packet_sha256 regardless of input key insertion order" do
      reordered_checks = readiness_checks.to_a.reverse.to_h
      packet_a = build_packet(readiness_checks: readiness_checks)
      packet_b = build_packet(readiness_checks: reordered_checks)

      expect(packet_a["packet_sha256"]).to eq(packet_b["packet_sha256"])
      expect(described_class.canonical_json(packet_a)).to eq(described_class.canonical_json(packet_b))
    end

    it "detects tampering on any sealed field" do
      packet = build_packet

      tampered_sha = packet.deep_dup
      tampered_sha["payroll_release_sha"] = "d" * 40
      expect { described_class.verify!(tampered_sha) }.to raise_error(described_class::TamperError, /checksum mismatch/)

      tampered_owner = packet.deep_dup
      tampered_owner["payment_owners"].first["owner"] = "native_payroll"
      expect { described_class.verify!(tampered_owner) }.to raise_error(described_class::TamperError, /checksum mismatch/)

      tampered_digest = packet.deep_dup
      tampered_digest["packet_sha256"] = "0" * 64
      expect { described_class.verify!(tampered_digest) }.to raise_error(described_class::TamperError, /checksum mismatch/)
    end

    it "refuses raw Float values so decimal amounts never lose precision" do
      bad_owners = payment_owners.deep_dup
      bad_owners.last["amount"] = 12.34
      expect { build_packet(payment_owners: bad_owners) }
        .to raise_error(described_class::InvalidPacketError, /floats/)
    end

    it "refuses PII keys, secret keys, and synthetic token keys at any depth" do
      %w[first_name last_name full_name email payable_to ssn bank_account_number api_key phone_number token].each do |key|
        bad_proof = rehearsal_proof.deep_dup
        bad_proof["scenarios"]["retired_external_path_refusal"][key] = "redacted"
        expect { build_packet(rehearsal_proof: bad_proof) }
          .to raise_error(described_class::PiiViolationError)
      end
    end

    it "refuses unknown keys and free-text worker names even when sealed with a fresh digest" do
      packet = build_packet

      # Unknown key inside a scenario (not in allowlist)
      with_unknown = packet.deep_dup
      with_unknown["rehearsal_proof"]["scenarios"]["retired_external_path_refusal"]["extra_note"] = "Maria Santos"
      with_unknown["packet_sha256"] = described_class.compute_sha256(with_unknown.except("packet_sha256"))
      expect { described_class.verify!(with_unknown) }
        .to raise_error(described_class::InvalidPacketError, /strict contract allowlist/)

      # Free-text worker name inside a closed-vocabulary code field
      with_free_text = packet.deep_dup
      with_free_text["readiness_checks"]["no_open_native_shifts"]["code"] = "Maria Santos"
      with_free_text["packet_sha256"] = described_class.compute_sha256(with_free_text.except("packet_sha256"))
      expect { described_class.verify!(with_free_text) }
        .to raise_error(described_class::InvalidPacketError, /closed-vocabulary/)

      # Snake-case worker name ("maria_santos") rejected by closed enums & closed ID prefixes
      with_snake_name = packet.deep_dup
      with_snake_name["readiness_checks"]["no_open_native_shifts"]["code"] = "maria_santos"
      with_snake_name["packet_sha256"] = described_class.compute_sha256(with_snake_name.except("packet_sha256"))
      expect { described_class.verify!(with_snake_name) }
        .to raise_error(described_class::InvalidPacketError, /closed-vocabulary/)

      with_snake_path_id = packet.deep_dup
      with_snake_path_id["payment_owners"].first["paying_paths"].first["path_id"] = "maria_santos"
      with_snake_path_id["packet_sha256"] = described_class.compute_sha256(with_snake_path_id.except("packet_sha256"))
      expect { described_class.verify!(with_snake_path_id) }
        .to raise_error(described_class::InvalidPacketError, /invalid format/)

      # Synthetic token key even with valid checksum
      with_token = packet.deep_dup
      with_token["rehearsal_proof"]["scenarios"]["retired_external_path_refusal"]["token"] = "raw-secret"
      with_token["packet_sha256"] = described_class.compute_sha256(with_token.except("packet_sha256"))
      expect { described_class.verify!(with_token) }
        .to raise_error(described_class::PiiViolationError)
    end

    it "enforces nested scenario outcomes and shadow unexplained_diff == 0 for live_activation_ready: true" do
      packet = build_packet

      # Nested phone failed while outer scenario header still says passed: true
      bad_phone = packet.deep_dup
      bad_phone["rehearsal_proof"]["scenarios"]["phone_and_kiosk_boundary_acceptance"]["phone"]["passed"] = false
      bad_phone["packet_sha256"] = described_class.compute_sha256(bad_phone.except("packet_sha256"))
      expect { described_class.verify!(bad_phone) }
        .to raise_error(described_class::InvalidPacketError, /live_activation_ready cannot be true/)

      # Nested kiosk failed while outer scenario header still says passed: true
      bad_kiosk = packet.deep_dup
      bad_kiosk["rehearsal_proof"]["scenarios"]["phone_and_kiosk_boundary_acceptance"]["kiosk"]["passed"] = false
      bad_kiosk["packet_sha256"] = described_class.compute_sha256(bad_kiosk.except("packet_sha256"))
      expect { described_class.verify!(bad_kiosk) }
        .to raise_error(described_class::InvalidPacketError, /live_activation_ready cannot be true/)

      # Non-200/201 duplicate_replay_status (e.g., 500) on phone or kiosk must be refused for live_activation_ready: true
      bad_phone_replay_proof = rehearsal_proof.deep_dup
      bad_phone_replay_proof["scenarios"]["phone_and_kiosk_boundary_acceptance"]["phone"]["duplicate_replay_status"] = 500
      expect { build_packet(rehearsal_proof: bad_phone_replay_proof, live_activation_ready: true) }
        .to raise_error(described_class::InvalidPacketError, /live_activation_ready cannot be true/)

      bad_phone_replay = packet.deep_dup
      bad_phone_replay["rehearsal_proof"]["scenarios"]["phone_and_kiosk_boundary_acceptance"]["phone"]["duplicate_replay_status"] = 500
      bad_phone_replay["packet_sha256"] = described_class.compute_sha256(bad_phone_replay.except("packet_sha256"))
      expect { described_class.verify!(bad_phone_replay) }
        .to raise_error(described_class::InvalidPacketError, /live_activation_ready cannot be true/)

      bad_kiosk_replay_proof = rehearsal_proof.deep_dup
      bad_kiosk_replay_proof["scenarios"]["phone_and_kiosk_boundary_acceptance"]["kiosk"]["duplicate_replay_status"] = 500
      expect { build_packet(rehearsal_proof: bad_kiosk_replay_proof, live_activation_ready: true) }
        .to raise_error(described_class::InvalidPacketError, /live_activation_ready cannot be true/)

      bad_kiosk_replay = packet.deep_dup
      bad_kiosk_replay["rehearsal_proof"]["scenarios"]["phone_and_kiosk_boundary_acceptance"]["kiosk"]["duplicate_replay_status"] = 500
      bad_kiosk_replay["packet_sha256"] = described_class.compute_sha256(bad_kiosk_replay.except("packet_sha256"))
      expect { described_class.verify!(bad_kiosk_replay) }
        .to raise_error(described_class::InvalidPacketError, /live_activation_ready cannot be true/)

      # Nested native delayed event blocked/unverified while outer delayed_external_event_recovery says passed: true
      bad_native_event = packet.deep_dup
      bad_native_event["rehearsal_proof"]["scenarios"]["delayed_external_event_recovery"]["native_period_delayed_event"]["passed"] = false
      bad_native_event["rehearsal_proof"]["scenarios"]["delayed_external_event_recovery"]["native_period_delayed_event"]["status"] = "blocked_pending_p3_16_fence"
      bad_native_event["packet_sha256"] = described_class.compute_sha256(bad_native_event.except("packet_sha256"))
      expect { described_class.verify!(bad_native_event) }
        .to raise_error(described_class::InvalidPacketError, /live_activation_ready cannot be true/)

      # Nonzero shadow unexplained_diff while release_and_date_pinning header says passed: true
      bad_shadow = packet.deep_dup
      bad_shadow["readiness_checks"]["release_and_date_pinning"]["shadow_unexplained_diff_count"] = 1
      bad_shadow["packet_sha256"] = described_class.compute_sha256(bad_shadow.except("packet_sha256"))
      expect { described_class.verify!(bad_shadow) }
        .to raise_error(described_class::InvalidPacketError, /live_activation_ready cannot be true/)
    end

    it "reconciles payment_owners against declared obligation counts and path owners" do
      # Contradictory paying_path owner vs obligation owner
      contradictory = payment_owners.deep_dup
      contradictory.first["paying_paths"].first["owner"] = "legacy_last_payroll"
      expect { build_packet(payment_owners: contradictory) }
        .to raise_error(described_class::InvalidPacketError, /contradicts/)

      # Empty payment_owners when unique_payment_owners declares total_obligations: 2
      expect { build_packet(payment_owners: [], live_activation_ready: false) }
        .to raise_error(described_class::InvalidPacketError, /does not match uniquely_owned_count/)
    end

    it "refuses leaked email or SSN values inside string fields" do
      bad_checks = readiness_checks.deep_dup
      bad_checks["no_open_native_shifts"]["code"] = "worker@example.com"
      expect { build_packet(readiness_checks: bad_checks) }
        .to raise_error(described_class::PiiViolationError)

      bad_checks_ssn = readiness_checks.deep_dup
      bad_checks_ssn["no_open_native_shifts"]["code"] = "123-45-6789"
      expect { build_packet(readiness_checks: bad_checks_ssn) }
        .to raise_error(described_class::PiiViolationError)
    end

    it "refuses live_activation_ready: true when fence is blocked/simulated, fence_state is not native_active, any scenario failed, or savepoint_rolled_back is false" do
      # 1. Blocked/non-live fence_mode with live_activation_ready: true
      blocked_proof = rehearsal_proof.deep_dup
      blocked_proof["fence_mode"] = "blocked_pending_p3_16_fence"
      expect { build_packet(rehearsal_proof: blocked_proof, live_activation_ready: true) }
        .to raise_error(described_class::InvalidPacketError, /live_activation_ready cannot be true/)

      # 2. Simulated fence_mode string rejected by closed vocabulary
      simulated_proof = rehearsal_proof.deep_dup
      simulated_proof["fence_mode"] = "simulated_fail_closed_seam"
      expect { build_packet(rehearsal_proof: simulated_proof, live_activation_ready: true) }
        .to raise_error(described_class::InvalidPacketError, /fence_mode/)

      # 3. fence_state == legacy_only with live_activation_ready: true
      legacy_fence_checks = readiness_checks.deep_dup
      legacy_fence_checks["period_ownership_fence_ready"]["fence_state"] = "legacy_only"
      expect { build_packet(readiness_checks: legacy_fence_checks, live_activation_ready: true) }
        .to raise_error(described_class::InvalidPacketError, /live_activation_ready cannot be true/)

      # 4. Failed scenario with live_activation_ready: true
      failed_scenario_proof = rehearsal_proof.deep_dup
      failed_scenario_proof["scenarios"]["retired_external_path_refusal"]["passed"] = false
      failed_scenario_proof["scenarios"]["retired_external_path_refusal"]["status"] = "failed"
      expect { build_packet(rehearsal_proof: failed_scenario_proof, live_activation_ready: true) }
        .to raise_error(described_class::InvalidPacketError, /live_activation_ready cannot be true/)

      # 5. savepoint_rolled_back: false with live_activation_ready: true
      unrolled_proof = rehearsal_proof.deep_dup
      unrolled_proof["savepoint_rolled_back"] = false
      expect { build_packet(rehearsal_proof: unrolled_proof, live_activation_ready: true) }
        .to raise_error(described_class::InvalidPacketError, /live_activation_ready cannot be true/)

      # Valid when live_activation_ready is honestly false
      packet = build_packet(rehearsal_proof: blocked_proof, live_activation_ready: false)
      expect(described_class.verify!(packet)).to be(true)
    end

    it "counts waiting old PINs as ready only where the tablet asks for a PIN alone, and still verifies packets sealed before they were counted" do
      checks = readiness_checks.deep_dup
      clock = checks["phone_clock_and_kiosk_readiness"].merge!("active_kiosk_worker_count" => 0, "waiting_legacy_pin_worker_count" => 3)
      expect(described_class.verify!(build_packet(readiness_checks: checks))).to be(true)

      clock["kiosk_identification_mode"] = "worker_code_and_pin"
      expect { build_packet(readiness_checks: checks) }
        .to raise_error(described_class::InvalidPacketError, /live_activation_ready cannot be true/)

      clock["active_kiosk_worker_count"] = 2
      clock.delete("waiting_legacy_pin_worker_count")
      expect(described_class.verify!(build_packet(readiness_checks: checks))).to be(true)
    end

    it "refuses duplicate obligation IDs, invalid owners, or paying_path_count != 1" do
      dup_owners = [ payment_owners.first, payment_owners.first.deep_dup ]
      expect { build_packet(payment_owners: dup_owners) }
        .to raise_error(described_class::InvalidPacketError, /duplicate obligation_id/)

      multi_path = payment_owners.deep_dup
      multi_path.first["paying_path_count"] = 2
      expect { build_packet(payment_owners: multi_path) }
        .to raise_error(described_class::InvalidPacketError, /paying_path_count must equal 1/)
    end

    it "seals and validates rehearsal_proof clock_mode and simulated_clock_at_utc while staying backward-compatible" do
      # Backward-compatible: packet without clock_mode / simulated_clock_at_utc still verifies.
      legacy_packet = build_packet
      expect(legacy_packet["rehearsal_proof"]).not_to have_key("clock_mode")
      expect(legacy_packet["rehearsal_proof"]).not_to have_key("simulated_clock_at_utc")
      expect(described_class.verify!(legacy_packet)).to be(true)

      # Live wall clock mode (omitted or nil simulated_clock_at_utc)
      live_proof = rehearsal_proof.merge("clock_mode" => "live_wall_clock")
      live_packet = build_packet(rehearsal_proof: live_proof)
      expect(live_packet["rehearsal_proof"]["clock_mode"]).to eq("live_wall_clock")
      expect(live_packet["rehearsal_proof"]).not_to have_key("simulated_clock_at_utc")
      expect(described_class.verify!(live_packet)).to be(true)

      live_nil_packet = build_packet(rehearsal_proof: live_proof.merge("simulated_clock_at_utc" => nil))
      expect(described_class.verify!(live_nil_packet)).to be(true)

      # Simulated boundary clock mode with real earlier recorded_at_utc
      sim_proof = rehearsal_proof.merge(
        "clock_mode" => "simulated_boundary_clock",
        "simulated_clock_at_utc" => "2026-12-31T14:05:00Z"
      )
      sim_packet = build_packet(rehearsal_proof: sim_proof, recorded_at_utc: Time.utc(2026, 12, 27, 1, 0, 0))
      expect(sim_packet["recorded_at_utc"]).to eq("2026-12-27T01:00:00Z")
      expect(sim_packet["rehearsal_proof"]["clock_mode"]).to eq("simulated_boundary_clock")
      expect(sim_packet["rehearsal_proof"]["simulated_clock_at_utc"]).to eq("2026-12-31T14:05:00Z")
      expect(described_class.verify!(sim_packet)).to be(true)

      # Tampering clock_mode or simulated_clock_at_utc fails checksum verification
      tampered_clock = sim_packet.deep_dup
      tampered_clock["rehearsal_proof"]["clock_mode"] = "live_wall_clock"
      expect { described_class.verify!(tampered_clock) }
        .to raise_error(described_class::TamperError, /checksum mismatch/)

      tampered_sim_time = sim_packet.deep_dup
      tampered_sim_time["rehearsal_proof"]["simulated_clock_at_utc"] = "2027-01-01T00:00:00Z"
      expect { described_class.verify!(tampered_sim_time) }
        .to raise_error(described_class::TamperError, /checksum mismatch/)

      # Invalid clock_mode enum rejected even when freshly sealed
      bad_mode_proof = rehearsal_proof.merge("clock_mode" => "manual_override")
      expect { build_packet(rehearsal_proof: bad_mode_proof) }
        .to raise_error(described_class::InvalidPacketError, /closed-vocabulary/)

      # simulated_boundary_clock requires a valid UTC simulated_clock_at_utc on or after native_effective_on (Pacific/Guam)
      missing_sim_time = rehearsal_proof.merge("clock_mode" => "simulated_boundary_clock")
      expect { build_packet(rehearsal_proof: missing_sim_time) }
        .to raise_error(described_class::InvalidPacketError, /simulated_clock_at_utc/)

      non_utc_sim_time = rehearsal_proof.merge(
        "clock_mode" => "simulated_boundary_clock",
        "simulated_clock_at_utc" => "2027-01-01T00:05:00+10:00"
      )
      expect { build_packet(rehearsal_proof: non_utc_sim_time) }
        .to raise_error(described_class::InvalidPacketError, /ISO-8601 UTC timestamp/)

      # 2026-12-31T13:59:59Z is 2026-12-31T23:59:59+10:00 in Pacific/Guam (< 2027-01-01)
      pre_boundary_sim_time = rehearsal_proof.merge(
        "clock_mode" => "simulated_boundary_clock",
        "simulated_clock_at_utc" => "2026-12-31T13:59:59Z"
      )
      expect { build_packet(rehearsal_proof: pre_boundary_sim_time) }
        .to raise_error(described_class::InvalidPacketError, /on or after native_effective_on/)

      # live_wall_clock cannot carry a non-nil simulated_clock_at_utc
      contradictory_live = rehearsal_proof.merge(
        "clock_mode" => "live_wall_clock",
        "simulated_clock_at_utc" => "2026-12-31T14:05:00Z"
      )
      expect { build_packet(rehearsal_proof: contradictory_live) }
        .to raise_error(described_class::InvalidPacketError, /only allowed when rehearsal_proof.clock_mode is simulated_boundary_clock/)

      # simulated_clock_at_utc without clock_mode is refused
      orphan_sim_time = rehearsal_proof.merge("simulated_clock_at_utc" => "2026-12-31T14:05:00Z")
      expect { build_packet(rehearsal_proof: orphan_sim_time) }
        .to raise_error(described_class::InvalidPacketError, /requires rehearsal_proof.clock_mode/)

      # Reconciles simulated_clock_at_utc against scenario, phone, and kiosk work_date in Pacific/Guam
      # 2027-01-01T14:05:00Z is 2027-01-02T00:05:00+10:00 (2027-01-02 in Guam), contradicting 2027-01-01 work dates
      contradictory_sim = sim_packet.deep_dup
      contradictory_sim["rehearsal_proof"]["simulated_clock_at_utc"] = "2027-01-01T14:05:00Z"
      contradictory_sim["packet_sha256"] = described_class.compute_sha256(contradictory_sim.except("packet_sha256"))
      expect { described_class.verify!(contradictory_sim) }
        .to raise_error(described_class::InvalidPacketError) do |error|
          expect(error.code).to eq("rehearsal_work_date_mismatch")
        end

      # Individual phone or kiosk work_date mismatch also fails closed when freshly sealed
      mismatched_phone = sim_packet.deep_dup
      mismatched_phone["rehearsal_proof"]["scenarios"]["phone_and_kiosk_boundary_acceptance"]["phone"]["work_date"] = "2027-01-02"
      mismatched_phone["packet_sha256"] = described_class.compute_sha256(mismatched_phone.except("packet_sha256"))
      expect { described_class.verify!(mismatched_phone) }
        .to raise_error(described_class::InvalidPacketError) do |error|
          expect(error.code).to eq("rehearsal_work_date_mismatch")
        end

      mismatched_kiosk = sim_packet.deep_dup
      mismatched_kiosk["rehearsal_proof"]["scenarios"]["phone_and_kiosk_boundary_acceptance"]["kiosk"]["work_date"] = "2027-01-02"
      mismatched_kiosk["packet_sha256"] = described_class.compute_sha256(mismatched_kiosk.except("packet_sha256"))
      expect { described_class.verify!(mismatched_kiosk) }
        .to raise_error(described_class::InvalidPacketError) do |error|
          expect(error.code).to eq("rehearsal_work_date_mismatch")
        end

      # Out-of-range ISO-8601 UTC time components are refused on both simulated_clock_at_utc and recorded_at_utc
      %w[
        2027-01-01T25:00:00Z
        2027-01-01T24:00:00Z
        2027-01-01T12:60:00Z
        2027-01-01T12:00:60Z
        2027-02-30T00:00:00Z
      ].each do |invalid_utc|
        bad_sim_ts = rehearsal_proof.merge(
          "clock_mode" => "simulated_boundary_clock",
          "simulated_clock_at_utc" => invalid_utc
        )
        expect { build_packet(rehearsal_proof: bad_sim_ts) }
          .to raise_error(described_class::InvalidPacketError) do |error|
            expect(error.code).to eq("simulated_clock_at_utc_invalid")
          end

        expect { build_packet(recorded_at_utc: invalid_utc) }
          .to raise_error(described_class::InvalidPacketError) do |error|
            expect(error.code).to eq("recorded_at_utc_invalid")
          end
      end
    end
  end
end
