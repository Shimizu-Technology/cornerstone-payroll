# frozen_string_literal: true

require "rails_helper"

# docs/TIMEKEEPING_PHONE_CLOCK_GA.md: timekeeping.phone_clock is generally
# available (off by default for every company) and a real company turns it on
# only once every go-live gate holds. The still-dark Phase 3 and native pay
# apply features stay demo-only.
RSpec.describe ModuleSwitch, "Phone clock go-live gates" do
  include ActiveSupport::Testing::TimeHelpers

  let(:key) { Timekeeping::PhoneClock::SWITCH_KEY }
  let(:organization) { create(:organization) }
  # Cornerstone Tax's practice company shape: a live company, no external time source.
  let(:company) { create(:company, organization: organization, payroll_environment: "live") }
  let(:actor) { create(:user, company: company, organization: organization, role: "org_admin") }
  let(:now) { Time.zone.parse("2026-12-14 01:00:00 UTC") }
  let(:readiness) { described_class::CHECKS.fetch(key).transform_values { |label| "Confirmed: #{label}" } }
  let(:claims) { { "sub" => "user_admin", "iat" => now.to_i, "fva" => [ 0, 0 ], "two_factor_enabled" => true } }

  around { |example| travel_to(now) { example.run } }

  def approve_wording!(target = company, by: actor)
    Timekeeping::PolicySettings.record_wording_approval!(company: target, actor: by, note: "Client approved the wording",
      expected_version: Timekeeping::PolicySettings.for(target).version)
  end

  def turn_on(target = company, user: actor, checks: readiness, session_claims: claims)
    described_class.turn_on!(target, key, actor: user, expected_id: nil, checks: checks, session_claims: session_claims)
  end

  # AIRE's shape: a live company connected to aire-services.
  def connect_aire!(target = company)
    create(:time_tracking_source, company: target, source_type: "aire_services", name: "AIRE")
  end

  describe "registration" do
    it "leaves the demo-only list, joins the second-factor list and names two readiness checks" do
      expect(described_class::DEMO_ONLY_KEYS).to eq([ "timekeeping.cutoff_controls", described_class::CERTIFIED_PAYROLL_KEY ])
      expect(described_class::SECOND_FACTOR_KEYS).to include(key)
      expect(described_class::CHECKS.fetch(key).keys).to eq(%w[workweek_and_breaks walkthrough])
      expect(described_class::LABELS.fetch(key)).to eq("Phone clock")
    end

    it "keeps the still-dark Phase 3 and certified payroll switches demo-only on a real company" do
      [ "timekeeping.cutoff_controls", described_class::CERTIFIED_PAYROLL_KEY ].each do |dark_key|
        expect(described_class.demo_only_key?(dark_key)).to be(true)
        expect(described_class.key_allowed_for_company?(company, dark_key)).to be(false)
        expect { described_class.turn_on!(company, dark_key, actor: actor, expected_id: nil) }
          .to raise_error(described_class::Invalid, described_class.demo_only_blocker(dark_key))
      end
      expect(described_class.key_allowed_for_company?(company, key)).to be(true)
    end
  end

  describe "off by default" do
    it "is off for a real company with nothing written" do
      expect(described_class.on?(company, key)).to be(false)
      expect(described_class.enabled_company_ids([ company ], key)).to be_empty
      expect { described_class.with_open!(company, key) { raise "unexpected write" } }.to raise_error(described_class::Off)
      expect(CompanyModuleSwitch.where(company: company, key: key)).to be_empty
    end
  end

  describe "turning it on for a real company" do
    it "refuses without the client's recorded wording approval" do
      expect { turn_on }.to raise_error(described_class::Invalid, Timekeeping::PolicySettings::KIOSK_WORDING_APPROVAL_BLOCKER)
      expect(CompanyModuleSwitch.where(company: company, key: key)).to be_empty
      expect(described_class.on?(company, key)).to be(false)
    end

    it "refuses a company with an active AIRE connection, in plain English, before asking for a second factor" do
      approve_wording!
      connect_aire!

      expect(described_class::PHONE_CLOCK_SINGLE_CLOCK_BLOCKER).to eq(
        "Disconnect or fence the active external timekeeping source before turning on Phone clock so workers cannot clock in two systems."
      )
      expect(described_class.phone_clock_single_clock_blocker(company)).to eq(described_class::PHONE_CLOCK_SINGLE_CLOCK_BLOCKER)
      expect { turn_on(session_claims: nil) }.to raise_error(described_class::Invalid, described_class::PHONE_CLOCK_SINGLE_CLOCK_BLOCKER)
      expect { turn_on }.to raise_error(described_class::Invalid, described_class::PHONE_CLOCK_SINGLE_CLOCK_BLOCKER)
      expect(CompanyModuleSwitch.where(company: company, key: key)).to be_empty
      expect(described_class.on?(company, key)).to be(false)
    end

    it "treats a custom or Cornerstone Tax external source the same as AIRE" do
      approve_wording!
      create(:time_tracking_source, company: company, source_type: "custom")
      expect { turn_on }.to raise_error(described_class::Invalid, described_class::PHONE_CLOCK_SINGLE_CLOCK_BLOCKER)
    end

    it "lets a company turn it on once its external source is disconnected" do
      approve_wording!
      source = connect_aire!
      expect { turn_on }.to raise_error(described_class::Invalid, described_class::PHONE_CLOCK_SINGLE_CLOCK_BLOCKER)

      source.update!(active: false)
      expect(described_class.phone_clock_single_clock_blocker(company)).to be_nil
      expect(turn_on).to be_open
    end

    it "only reads another company's source as that company's" do
      approve_wording!
      other = create(:company, organization: organization, payroll_environment: "live")
      connect_aire!(other)
      expect(described_class.phone_clock_single_clock_blocker(company)).to be_nil
      expect(turn_on).to be_open
    end

    context "when a period ownership fence exists (p3.16)" do
      let(:fence_model) { double("TimekeepingPeriodOwnershipFence") }

      def stub_fence(native_active:)
        allow(fence_model).to receive(:where).with(company_id: company.id, state: "native_active")
          .and_return(double("fence scope", exists?: native_active))
        stub_const("TimekeepingPeriodOwnershipFence", fence_model)
      end

      before do
        approve_wording!
        connect_aire!
      end

      it "still refuses while the fence is not natively active" do
        stub_fence(native_active: false)
        expect { turn_on }.to raise_error(described_class::Invalid, described_class::PHONE_CLOCK_SINGLE_CLOCK_BLOCKER)
      end

      it "allows the turn-on once native ownership is actively fenced" do
        stub_fence(native_active: true)
        expect(described_class.phone_clock_single_clock_blocker(company)).to be_nil
        expect(turn_on).to be_open
      end
    end

    it "needs a fresh second factor, never a first factor or an impersonation token" do
      approve_wording!
      refused = {
        "missing" => nil,
        "first factor only" => claims.merge("fva" => [ 0, -1 ]),
        "stale" => claims.merge("fva" => [ 0, 30 ]),
        "not enrolled" => claims.merge("two_factor_enabled" => false),
        "impersonated" => claims.merge("act" => { "sub" => "user_support" })
      }
      refused.each do |label, session_claims|
        expect { turn_on(session_claims: session_claims) }.to raise_error(described_class::StepUpRequired, /Phone clock/), label
      end
      expect(CompanyModuleSwitch.where(company: company, key: key)).to be_empty
    end

    it "needs a result for each readiness check, before the second factor" do
      approve_wording!
      expect { turn_on(checks: {}, session_claims: nil) }.to raise_error(described_class::Invalid, /readiness check/)
      expect { turn_on(checks: { "walkthrough" => "Passed" }) }.to raise_error(described_class::Invalid, /readiness check/)
      expect { turn_on(checks: readiness.merge("walkthrough" => " ")) }.to raise_error(described_class::Invalid, /readiness result/)
    end

    it "turns on, records who verified what, and audits the change when every gate holds" do
      approve_wording!

      activation = turn_on
      expect(activation).to be_open
      expect(activation.checks.map { |check| check["key"] }).to eq(%w[workweek_and_breaks walkthrough])
      expect(described_class.on?(company, key)).to be(true)
      expect(described_class.enabled_company_ids([ company ], key)).to eq([ company.id ])
      expect(AuditLog.where(action: "module_switch#turned_on", record_id: activation.id, company_id: company.id)).to exist

      off = described_class.turn_off!(company, key, actor: actor, expected_id: activation.id, reason: "Pause for the weekend")
      expect(off.reload).not_to be_open
      expect(described_class.on?(company, key)).to be(false)
    end

    it "keeps the Phase 3 switches dark on the same company while Phone clock is on" do
      approve_wording!
      turn_on

      expect { described_class.turn_on!(company, "timekeeping.cutoff_controls", actor: actor, expected_id: nil) }
        .to raise_error(described_class::Invalid, described_class.demo_only_blocker("timekeeping.cutoff_controls"))
      expect(Timekeeping::Cutoff.enabled?(company)).to be(false)
      expect(ExternalWorkforceHistory::Gate.enabled?(company)).to be(false)
      expect(WorkerStatements.available?(company)).to be(false)

      # Even a stray open row reads as off.
      CompanyModuleSwitch.create!(company: company, key: "timekeeping.cutoff_controls", turned_on_at: now, turned_on_by: actor)
      expect(described_class.on?(company, "timekeeping.cutoff_controls")).to be(false)
      expect(Timekeeping::Cutoff.enabled?(company)).to be(false)
    end
  end

  describe "demo setup" do
    it "turns it on for a demo company with no wording approval, no second factor and no external source" do
      demo = create_live_demo_company(organization: organization)
      activation = described_class.turn_on_for_demo!(demo, key, actor: actor, expected_id: nil)

      expect(activation).to be_open
      expect(activation.checks.map { |check| check["key"] }).to eq(%w[workweek_and_breaks walkthrough])
      expect(activation.checks.map { |check| check["result"] }).to all(start_with("Demo-only readiness override"))
      expect(AuditLog.find_by!(action: "module_switch#turned_on", record_id: activation.id).metadata)
        .to include("demo_setup" => true, "second_factor_waived_for_demo" => true)
    end

    it "refuses a real company, which always goes through turn_on! and its gates" do
      expect { described_class.turn_on_for_demo!(company, key, actor: actor, expected_id: nil) }
        .to raise_error(described_class::Forbidden, described_class::DEMO_ONLY_ACTIVATION_ERROR)
    end
  end
end
