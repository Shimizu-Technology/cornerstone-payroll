# frozen_string_literal: true

require "rails_helper"

# p3.16 (#889) x the Phone clock single-clock rule (#1308/#1320). A company
# with an active external time source keeps Phone clock off unless a period
# ownership fence is bound to that source: then every work date has exactly
# one writer, and the AIRE -> native handoff can begin before Phone clock is
# on and complete after it.
RSpec.describe ModuleSwitch, "single clock with a period ownership fence" do
  include ActiveSupport::Testing::TimeHelpers
  include PeriodOwnershipFenceHelpers

  let(:guam) { Time.find_zone!("Pacific/Guam") }
  let(:organization) { create(:organization) }
  let(:company) { fence_demo_company(organization: organization) }
  let(:admin) { create(:user, role: :org_admin, organization: organization, company: company) }
  let(:effective_on) { Date.new(2026, 12, 16) }
  let(:fence_service) { Timekeeping::PeriodOwnershipFence }
  let(:blocker) { described_class::PHONE_CLOCK_SINGLE_CLOCK_BLOCKER }

  around { |example| travel_to(guam.local(2026, 12, 10, 9, 0)) { example.run } }

  def with_tenant(&block)
    TenantScope.with_company(company.id, &block)
  end

  def turn_on_phone_clock!
    with_tenant { described_class.turn_on_for_demo!(company, described_class::PHONE_CLOCK_KEY, actor: admin, expected_id: nil) }
  end

  def single_clock_blocker
    with_tenant { described_class.phone_clock_single_clock_blocker(company) }
  end

  def begin_activation!
    with_tenant do
      fence_transitions(company, admin).begin_activation(
        request_id: SecureRandom.uuid, native_effective_on: effective_on.iso8601, expected_generation: 0,
        reason: "Native timekeeping starts with the December 16 period"
      )
    end
  end

  describe "refused: an unfenced overlap" do
    it "keeps Phone clock off for an active source with no fence" do
      fence_source!(company)

      expect(single_clock_blocker).to eq(blocker)
      expect { turn_on_phone_clock! }.to raise_error(described_class::Invalid, blocker)
      expect(described_class.on?(company, described_class::PHONE_CLOCK_KEY)).to be(false)
    end

    it "keeps Phone clock off when the fence is not bound to the active source" do
      fence_source!(company)
      force_fence!(company, admin, state: "legacy_only", generation: 0, source: nil)

      expect(single_clock_blocker).to eq(blocker)
      expect { turn_on_phone_clock! }.to raise_error(described_class::Invalid, blocker)
    end

    it "keeps Phone clock off while the active source is not the one the fence binds" do
      bound = fence_source!(company)
      force_fence!(company, admin, state: "activating_native", source: bound)
      with_tenant { bound.update_columns(active: false) }
      fence_source!(company, source_type: "custom")

      expect(single_clock_blocker).to eq(blocker)
      expect { turn_on_phone_clock! }.to raise_error(described_class::Invalid, blocker)
    end

    it "does not open the handoff for a company with no active source and the switches off" do
      expect(fence_service.armable?(company)).to be(false)
      expect { begin_activation! }.to raise_error(described_class::Off)
      expect(with_tenant { TimekeepingPeriodOwnershipFence.where(company_id: company.id).count }).to eq(0)
    end

    it "keeps the handoff dark for a real company" do
      real = create(:company, organization: organization, payroll_environment: "live")
      expect(fence_service.armable?(real)).to be(false)
      expect(fence_service.enabled?(real)).to be(false)
    end
  end

  describe "allowed: a fenced cutover" do
    %w[legacy_only activating_native native_active rolling_back_to_legacy].each do |state|
      it "lets Phone clock on while a #{state} fence binds the only active source" do
        source = fence_source!(company)
        force_fence!(company, admin, state: state, generation: state == "legacy_only" ? 0 : 1, source: source)

        expect(single_clock_blocker).to be_nil
        expect(turn_on_phone_clock!).to be_open
      end
    end

    it "begins the handoff with Phone clock off, then turns Phone clock on and completes it" do
      source = fence_source!(company)
      expect(fence_service.enabled?(company)).to be(false)
      expect(fence_service.armable?(company)).to be(true)

      result = begin_activation!
      expect(result.fence).to have_attributes(state: "activating_native", activation_generation: 1, time_tracking_source_id: source.id)
      expect(single_clock_blocker).to be_nil

      enable_fence_switches!(company, admin)
      expect(fence_service.enabled?(company)).to be(true)
      # Phone clock is on, but no native date is open until the handoff completes.
      expect(with_tenant { fence_service.native_block(company: company, work_dates: [ effective_on ]) }).to be_present

      fence = with_tenant { fence_service.fence_for(company) }
      completed = with_tenant do
        fence_transitions(company, admin).complete_activation(
          request_id: SecureRandom.uuid, expected_generation: fence.activation_generation,
          external_fence_verification: external_fence_verification(fence, source), reason: "External source fenced"
        )
      end
      expect(completed.fence.state).to eq("native_active")
      expect(with_tenant { fence_service.native_block(company: company, work_dates: [ effective_on ]) }).to be_nil
      expect(with_tenant { fence_service.native_block(company: company, work_dates: [ effective_on - 1 ]) }).to be_present
    end

    it "opens only arming and aborting without the switches: completing, and rolling back an active handoff, still need them" do
      source = fence_source!(company)
      force_fence!(company, admin, state: "activating_native", source: source)
      expect do
        with_tenant do
          fence_transitions(company, admin).complete_activation(request_id: SecureRandom.uuid, expected_generation: 1,
            external_fence_verification: nil, reason: "Complete")
        end
      end.to raise_error(described_class::Off)

      other = fence_demo_company(organization: organization)
      other_source = fence_source!(other)
      force_fence!(other, admin, state: "native_active", source: other_source)
      expect do
        TenantScope.with_company(other.id) do
          fence_transitions(other, admin).begin_rollback(request_id: SecureRandom.uuid, expected_generation: 1, reason: "Roll back")
        end
      end.to raise_error(described_class::Off)
    end
  end
end
