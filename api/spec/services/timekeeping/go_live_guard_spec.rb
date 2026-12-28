# frozen_string_literal: true

require "rails_helper"

# Timekeeping UX plan v2.1 (P1-4): a real company can't start time tracking
# while earlier approved or committed payroll has no commit seal, because
# PayrollSourceFreshness would hold those runs' payments.
RSpec.describe Timekeeping::GoLiveGuard do
  include ActiveSupport::Testing::TimeHelpers

  let(:key) { Timekeeping::PhoneClock::SWITCH_KEY }
  let(:organization) { create(:organization) }
  let(:company) { create(:company, organization: organization, payroll_environment: "live") }
  let(:actor) { create(:user, company: company, organization: organization, role: "org_admin") }
  let(:now) { Time.zone.parse("2026-12-14 01:00:00 UTC") }
  let(:readiness) { ModuleSwitch::CHECKS.fetch(key).transform_values { |label| "Confirmed: #{label}" } }
  let(:claims) { { "sub" => "user_admin", "iat" => now.to_i, "fva" => [ 0, 0 ], "two_factor_enabled" => true } }
  let(:digest) { "a" * 64 }

  around { |example| travel_to(now) { example.run } }

  def run!(target = company, status: "committed", purpose: "regular", pay_date: Date.new(2026, 11, 13), **attributes)
    create(:pay_period, company: target, status: status, run_purpose: purpose, pay_date: pay_date,
      start_date: pay_date - 19, end_date: pay_date - 6, committed_at: (Time.current if status == "committed"),
      includes_base_salary: purpose == "regular", **attributes)
  end

  def commit_seal!(period)
    PayrollSourceSeal.create!(company_id: period.company_id, pay_period_id: period.id, stage: "commit",
      payable_revision_digest: digest, source_digest: digest, spanning_started_on: period.start_date,
      spanning_ended_on: period.end_date, material_ended_on: period.end_date, sealed_at: Time.current, evidence: {})
  end

  def approve_wording!
    Timekeeping::PolicySettings.record_wording_approval!(company: company, actor: actor, note: "Client approved the wording",
      expected_version: Timekeeping::PolicySettings.for(company).version,
      expected_wording_revision: Timekeeping::PolicySettings::KIOSK_WORDING_REVISION)
  end

  def turn_on
    ModuleSwitch.turn_on!(company, key, actor: actor, expected_id: nil, checks: readiness, session_claims: claims)
  end

  describe ".blocker" do
    it "passes a company with no approved or committed payroll, ignoring drafts and calculated runs" do
      expect(described_class.blocker(company)).to be_nil
      run!(status: "draft")
      run!(status: "calculated", pay_date: Date.new(2026, 11, 27))
      expect(described_class.blocker(company)).to be_nil
    end

    it "lists committed and approved runs of every type that have no commit seal" do
      run!(pay_date: Date.new(2026, 11, 13))
      run!(status: "approved", purpose: "bonus", pay_date: Date.new(2026, 12, 4))
      run!(purpose: "off_cycle_tips", pay_date: Date.new(2026, 11, 20))
      run!(purpose: "adjustment", pay_date: Date.new(2026, 11, 21))

      message = described_class.blocker(company)
      expect(message).to start_with("Time tracking can't start for this company yet. It has 4 pay runs approved or committed")
      expect(message).to include("regular payroll paid Nov 13, 2026 (committed); off-cycle tips payroll paid Nov 20, 2026 (committed); " \
        "adjustment payroll paid Nov 21, 2026 (committed); bonus payroll paid Dec 4, 2026 (approved, not committed)")
      expect(message).to include("checks couldn't be printed, reprinted or recorded as issued")
      expect(message).to include("until the fix for earlier payroll ships")
    end

    it "passes once every approved or committed run has a commit seal, and counts only this company's runs" do
      commit_seal!(run!)
      run!(create(:company, organization: organization, payroll_environment: "live"))
      expect(described_class.blocker(company)).to be_nil
    end

    it "accepts an approved run whose approval seal PayrollSourceFreshness would check it against" do
      period = run!(status: "approved", pay_date: Date.new(2026, 12, 4))
      period.update_columns(approved_at: Time.current)
      expect(described_class.blocker(company)).to include("regular payroll paid Dec 4, 2026 (approved, not committed)")

      # A commit-stage seal doesn't cover an approved run; its staff approval seal does.
      commit_seal!(period)
      expect(described_class.blocker(company)).to be_present
      PayrollSourceSeal.create!(company_id: company.id, pay_period_id: period.id, stage: "staff_approval",
        payable_revision_digest: digest, source_digest: digest, spanning_started_on: period.start_date,
        spanning_ended_on: period.end_date, material_ended_on: period.end_date, sealed_at: period.approved_at, evidence: {})
      expect(described_class.blocker(company)).to be_nil
    end

    # W-F PR 4: only with PAYROLL_SOURCE_HOLD_RULE off. With it on a voided
    # run pays nobody and is left out (go_live_guard_hold_rule_spec.rb).
    it "counts a voided committed run without a seal with the setting off, says it was voided, and leaves it out with it on" do
      run!(correction_status: "voided", voided_at: Time.current, void_reason: "Wrong week")
      expect(described_class.blocker(company)).to include("regular payroll paid Nov 13, 2026 (committed, voided)")

      previous = ENV.fetch(PayrollSourceFreshness::HOLD_RULE_ENV, nil)
      ENV[PayrollSourceFreshness::HOLD_RULE_ENV] = "on"
      expect(described_class.unsealed_runs(company)).to be_empty
      expect(described_class.blocker(company)).to be_nil
    ensure
      previous.nil? ? ENV.delete(PayrollSourceFreshness::HOLD_RULE_ENV) : ENV[PayrollSourceFreshness::HOLD_RULE_ENV] = previous
    end

    it "names five runs and counts the rest" do
      7.times { |index| run!(pay_date: Date.new(2026, 8, 7) + (14 * index)) }
      message = described_class.blocker(company)
      expect(message).to include("It has 7 pay runs").and include("and 2 more")
      expect(message.scan(/regular payroll paid/).size).to eq(5)
    end

    it "exempts demo companies and test workspaces" do
      demo = create(:company, organization: organization, payroll_environment: "live", demo: true)
      run!(demo)
      expect(described_class.blocker(demo)).to be_nil

      workspace = build(:company, organization: organization, payroll_environment: "migration_rehearsal")
      expect(described_class.applies_to?(workspace)).to be(false)
    end
  end

  describe "turning on the phone clock" do
    it "refuses a real company with unsealed earlier payroll and writes nothing, then allows it once sealed" do
      approve_wording!
      period = run!

      expect { turn_on }.to raise_error(ModuleSwitch::Invalid, described_class.blocker(company))
      expect(CompanyModuleSwitch.where(company: company, key: key)).to be_empty

      commit_seal!(period)
      expect(turn_on).to be_open
    end

    it "still lets demo setup turn it on for a demo company with unsealed payroll" do
      demo = create(:company, organization: organization, payroll_environment: "live", demo: true,
        test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "go-live-guard-demo" })
      run!(demo)
      activation = TenantScope.with_company(demo.id) do
        ModuleSwitch.turn_on_for_demo!(demo, key, actor: actor, expected_id: nil)
      end
      expect(activation).to be_open
    end
  end

  describe "Tax cutover readiness" do
    it "never reports the phone clock ready while switch-on would refuse" do
      approve_wording!
      run!
      result = TaxCutover::ReadinessChecker.new(organization_id: organization.id.to_s, practice_company_id: company.id.to_s,
        mode: :pre_cutover, env: {}).call
      phone = result[:checks].find { |entry| entry[:key] == "phone_clock" }
      expect(phone).to include(ready: false)
      expect(phone[:blocking_checks]).to include("earlier_payroll_unsealed")
    end
  end
end
