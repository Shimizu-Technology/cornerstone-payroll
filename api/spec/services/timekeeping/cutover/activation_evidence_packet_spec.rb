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
      release_and_date_pinning: { passed: true, code: "ok" },
      no_boundary_spanning_pay_periods: { passed: true, code: "ok", spanning_pay_period_count: 0 },
      period_ownership_fence_ready: { passed: true, code: "ok", fence_installed: true },
      unique_payment_owners: { passed: true, code: "ok", unowned_count: 0, doubly_owned_count: 0 }
    }
  end

  let(:rehearsal_proof) do
    {
      passed: true,
      savepoint_rolled_back: true,
      fence_mode: "live_p3_16_fence",
      scenarios: {
        phone_and_kiosk_boundary_acceptance: { passed: true, work_date: effective_on },
        retired_external_path_refusal: { passed: true, expected_refusal_code: "period_owned_by_native_timekeeping" },
        zero_persisted_side_effects: { passed: true, table_diff_count: 0 }
      }
    }
  end

  let(:payment_owners) do
    [
      { obligation_id: "pay_period:20", obligation_type: "pay_period", record_id: 20, owner: "native_payroll" },
      { obligation_id: "non_employee_check:10", obligation_type: "non_employee_check", record_id: 10, owner: "legacy_last_payroll", amount: BigDecimal("250.50") }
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
      packet_a = build_packet(
        readiness_checks: { z_gate: { passed: true, code: "ok" }, a_gate: { code: "ok", passed: true } }
      )
      packet_b = build_packet(
        readiness_checks: { "a_gate" => { "passed" => true, "code" => "ok" }, "z_gate" => { "code" => "ok", "passed" => true } }
      )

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
      expect do
        build_packet(
          payment_owners: [
            { obligation_id: "non_employee_check:1", owner: "legacy_last_payroll", amount: 12.34 }
          ]
        )
      end.to raise_error(described_class::InvalidPacketError, /floats/)
    end

    it "refuses PII keys and secret keys at any depth" do
      %w[first_name last_name full_name email payable_to ssn bank_account_number api_key phone_number].each do |key|
        expect do
          build_packet(
            rehearsal_proof: rehearsal_proof.merge(nested: { key => "redacted" })
          )
        end.to raise_error(described_class::PiiViolationError)
      end
    end

    it "refuses leaked email or SSN values inside string fields" do
      expect do
        build_packet(
          rehearsal_proof: rehearsal_proof.merge(note_code: "worker@example.com")
        )
      end.to raise_error(described_class::PiiViolationError)

      expect do
        build_packet(
          rehearsal_proof: rehearsal_proof.merge(note_code: "123-45-6789")
        )
      end.to raise_error(described_class::PiiViolationError)
    end

    it "refuses live_activation_ready: true when a readiness check or rehearsal failed" do
      expect do
        build_packet(
          readiness_checks: readiness_checks.merge(period_ownership_fence_ready: { passed: false, code: "period_ownership_fence_missing" }),
          live_activation_ready: true
        )
      end.to raise_error(described_class::InvalidPacketError, /live_activation_ready cannot be true/)

      packet = build_packet(
        readiness_checks: readiness_checks.merge(period_ownership_fence_ready: { passed: false, code: "period_ownership_fence_missing" }),
        live_activation_ready: false
      )
      expect(described_class.verify!(packet)).to be(true)
    end

    it "refuses duplicate or invalid payment_owners entries" do
      expect do
        build_packet(
          payment_owners: [
            { obligation_id: "pay_period:1", owner: "legacy_last_payroll" },
            { obligation_id: "pay_period:1", owner: "native_payroll" }
          ]
        )
      end.to raise_error(described_class::InvalidPacketError, /duplicate obligation_id/)

      expect do
        build_packet(
          payment_owners: [
            { obligation_id: "pay_period:1", owner: "both_systems" }
          ]
        )
      end.to raise_error(described_class::InvalidPacketError, /valid payment owner/)
    end
  end
end
